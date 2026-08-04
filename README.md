# Local WordPress restores from Duplicator backups

Spin up a local Docker copy of a WordPress site from a
[Duplicator](https://duplicator.com/) backup, fully automatically — no
browser, no manual wizard clicking.

```bash
./restore.sh duplicator-staging/<name>/
```

That's it. When it finishes, the site is live at http://localhost:8080.

## Usage

```
./restore.sh <archive.zip> <installer.php> [local-url]
./restore.sh <directory-containing-both> [local-url]
```

Both the archive and its matching installer file are required — there's no
default location `restore.sh` falls back to. Pass them as two explicit
paths, or point at a directory containing exactly one of each and they're
found automatically. If a directory has zero or more than one match for
either file, `restore.sh` errors out and asks for explicit paths instead of
guessing which one you meant.

| Argument | Required? | Notes |
|----------|-----------|-------|
| `archive.zip` | Yes (explicit-path form) | A Duplicator `*_archive.zip`. |
| `installer.php` | Yes (explicit-path form) | Duplicator's matching installer — either plain-named or timestamp-prefixed, e.g. `20260801_teeehn_002_..._installer.php`. |
| `directory` | Yes (directory form) | A folder containing exactly one `*_archive.zip` and one `*installer.php`. |
| `local-url` | No — defaults to `http://localhost:8080` | Always the last argument, in either form. |

Examples:

```bash
# Directory form: auto-discover the archive + installer inside it
./restore.sh duplicator-staging/some-backup/

# Directory form with a custom local URL
./restore.sh duplicator-staging/some-backup/ http://localhost:9090

# Explicit-path form (needed if a directory has more than one archive or
# installer in it)
./restore.sh duplicator-staging/some-backup/archive.zip duplicator-staging/some-backup/installer.php

# Explicit-path form with a custom local URL
./restore.sh duplicator-staging/some-backup/archive.zip duplicator-staging/some-backup/installer.php http://localhost:9090
```

Every run is destructive and idempotent: it always resets the local stack
first (see the warning below), so running it again — same archive or a
different one — always produces a clean, known-good result rather than
layering on top of whatever was there before.

## Restoring another site

1. Get a Duplicator backup pair — an installer file and a matching
   `..._archive.zip`. Duplicator always produces these two files together
   from the same export; you need both, in the same folder. The installer is
   sometimes named plain `installer.php`, sometimes prefixed with the same
   timestamp/hash as the archive (e.g. `20260801_teeehn_002_..._installer.php`)
   — either naming convention is matched automatically.
2. Drop them together in their own folder (`duplicator-staging/<name>/` is
   the convention this project uses, but any path works).
3. Run it — see "Usage" above for the exact command and arguments.

**Destructive by design**: every run does `docker compose down -v` and wipes
`./wordpress`, so each restore starts from a truly clean slate. It only ever
touches this project's local containers/volumes.

When it's done you get:

| Service    | URL                     |
|------------|-------------------------|
| WordPress  | http://localhost:8080   |
| phpMyAdmin | http://localhost:8081   |
| MySQL      | localhost:3306          |

DB credentials live in `.env` (created from `.env.example` on first run).

### Restoring a *different* site side by side

The stack is single-site per `docker compose` project. To keep two restored
sites running at once, run a second copy of this project directory with a
different `COMPOSE_PROJECT_NAME` (or just a separate git clone) and a
different local port in the `./restore.sh <archive> http://localhost:<port>`
call — remember to also change the `ports:` mappings in that copy's
`docker-compose.yml` so they don't collide with the first one.

## What `restore.sh` actually does

1. **Detects the table prefix and original site URL** by grepping the
   `dup-database*.sql` dump straight out of the zip (no extraction needed) —
   used to configure the WordPress container and shown for reference.
2. **Resets the stack**: `docker compose down -v`, wipes `./wordpress`.
3. **Stages `installer.php` + the archive** into an otherwise-empty
   `./wordpress`, so Duplicator's own installer does a clean extract.
4. **Writes `.env`** with the detected table prefix.
5. **Brings up `db`, `wordpress`, `phpmyadmin`, `wpcli`** and waits for Apache
   to respond.
6. **Runs `dup_installer_automate.py`**, which drives the entire Duplicator
   install wizard over plain HTTP — this is the part that used to require a
   human clicking through a browser. See below for how it works.
7. **Fixes `wp-config.php`**: strips a `require_once .../wp-config-hosting.php`
   line if present (see "Known fixups" below). No-op for backups that don't
   have it.
8. **Deletes the installer files** (`dup-installer/`, `installer.php`, the
   archive, the bootlog) from the live webroot.
9. **Clears Divi's cached CSS and per-page shortcode computation** — two
   separate stale-cache layers left over from whatever state the site was in
   when the backup was taken (see "Known post-restore fixups" below).
10. **Removes stock plugins/themes** that the base WordPress Docker image
    pre-seeded but that aren't actually part of this site (see "Known
    post-restore fixups" below).
11. **Verifies** the homepage returns HTTP 200 and reports the result.

## Why not just `mysql < dump.sql`?

The obvious approach — import the SQL dump with the plain `mysql` CLI via
Docker's `docker-entrypoint-initdb.d` — silently corrupts the site.

A bare `mysql` client connection defaults to a **latin1** charset. Duplicator's
dump has no `SET NAMES utf8mb4` line at the top (unlike a normal
`mysqldump` export), because Duplicator assumes its own PHP installer will set
the charset via `mysqli_set_charset()` before running any queries — it was
never designed to be piped through the generic CLI client.

Importing it that way double-encodes every multi-byte UTF-8 character. That's
visible in obvious places (an en-dash rendering as `â€“`), but the real damage
is invisible: WordPress option values are PHP-serialized (`s:5:"hello"` — the
`5` is a *byte length*). Re-encoding a multi-byte character shifts that count
out of sync, so `unserialize()` silently truncates the whole array. On this
project's test site, that turned Divi's theme-options array from 213 keys
down to 13 — logo, phone number, accent color, button radius, nav colors all
"missing" — without a single error being raised anywhere. It looked exactly
like the backup was incomplete. It wasn't; the import broke it.

Duplicator's own `installer.php` sets the charset correctly and avoids this
entirely, which is why this project automates *that* instead of writing a
from-scratch import path.

## How the installer automation works

`dup_installer_automate.py` was built by reading `dup-installer`'s actual
PHP/JS source (unzip the archive and look under `dup-installer/` — it's not
obfuscated) rather than screen-scraping a rendered page. Key findings:

- **Entry point redirect**: `installer.php`'s first response isn't the wizard
  — it's a small bootstrap page whose only job is to have JS auto-submit a
  hidden form to `dup-installer/main.installer.php`. The script replicates
  that POST directly.
- **Everything is one AJAX endpoint**: every wizard action is a POST to
  `dup-installer/main.installer.php` with `ctrl_action=ajax`,
  `ajax_action=<name>`, and a per-action CSRF token
  (`ctrls/classes/class.ctrl.ajax.php`).
- **Tokens live in a file, not a session**: `DUPX_CSRF` persists tokens to
  `dup-installer-csrf__<hash>.txt` and reuses existing values rather than
  rotating them. That means a single page load yields every token needed for
  the entire run — no cookie-jar choreography required.
- **The action sequence** comes from `templates/default/scripts/modules/
  package-deploy.php`'s `oneStepDeploy` (the "Basic" one-click install path):
  `sparam_s1` (submit DB connection) → `validate` → `extract` → `dbinstall` →
  `webupdate` → `finalpre` → `finalafter`. `extract`, `dbinstall`, and
  `webupdate` are chunked for large archives/dumps and get re-posted (same
  token) until Duplicator reports each one done.
- **`validate` isn't optional**, even though `oneStepDeploy` doesn't call it:
  in a real browser it runs automatically on page load
  (`DUPX_Validation_manager::validateOnLoad()`), and it sets a server-side
  flag that `extract` checks for. Skip it and extraction fails with
  `"Installer isn't validated"`. This was found empirically, not by reading
  the code — worth knowing if you're modifying the script.
- **`autoclean` doesn't actually delete files** without a real wp-admin login
  session (also found empirically) — it just records a preference. That's
  why `restore.sh` deletes the installer files itself afterward with `rm -rf`
  rather than relying on Duplicator to do it.

### Caveat

This protocol was reverse-engineered against **Duplicator Lite 1.5.16.1**. It
isn't a documented public API, so a future Duplicator version could change
action names, token format, or the step sequence and break
`dup_installer_automate.py`. The script fails loudly with Duplicator's actual
error message rather than hanging silently, so a break should be obvious
rather than mysterious. If it does break, `ctrls/classes/class.ctrl.ajax.php`
and `templates/default/scripts/modules/package-deploy.php` inside the
archive's `dup-installer/` folder are the first two files to diff against a
newer version.

## Known post-restore fixups

- **External hosting-config include**: some managed WordPress hosts keep real
  DB credentials in a file outside the webroot
  (`../configs/wp-config-hosting.php`) and have the site's `wp-config.php`
  `require_once` it. Duplicator preserves that line as "custom code" when it
  regenerates `wp-config.php`, but that file doesn't exist outside the
  original host's infrastructure, so every request fatal-errors until it's
  removed. `restore.sh` strips any line containing `wp-config-hosting.php`
  after the install — a no-op if the backup doesn't have one.
- **Redis object cache**: some sites ship an Object Cache Pro / Redis
  `wp-content/object-cache.php` drop-in. `docker-compose.yml` sets
  `WP_REDIS_DISABLED=1`, which that drop-in checks and falls back to core
  file-based caching — no Redis container needed locally.
- **Stock plugins/themes from the base Docker image**: when `restore.sh`
  stages `installer.php` + the archive into an otherwise-empty `./wordpress`,
  the `wordpress:*-apache` image's entrypoint sees an incomplete install and
  pre-seeds the webroot with a full stock WordPress release *first* —
  default plugins (Akismet, Hello Dolly) and default themes — before
  `installer.php` ever runs. Duplicator's extraction overwrites anything the
  real archive contains but doesn't delete what it doesn't mention, so these
  stock files are left behind, present but inactive. This matters beyond
  clutter: if you ever build a *new* Duplicator package from the local site
  (e.g. to push edits to staging), these would get bundled into it too.
  `restore.sh` removes any `wp-content/plugins/*` or `wp-content/themes/*`
  entry that isn't actually listed in the archive's own file manifest — found
  by comparing file timestamps (everything from the real site lands at the
  same restore-time timestamp; stock image files carry the image's build
  date instead).
- **Stale Divi cache (two separate layers)**: the archive ships whatever
  cache Divi had computed as of backup time. If page content changed after
  that cache was generated — e.g. edited shortly before taking the backup —
  the cache can mismatch the actual saved content. This isn't cosmetic: it
  can make specific modules (icons, entrance animations, etc.) silently
  render wrong with no errors anywhere, since nothing is actually broken —
  the cache just doesn't match the content anymore. Found this the hard way
  restoring a "Home page updated" backup where three provider-photo modules
  rendered as permanently invisible (`opacity: 0`, entrance animation stuck)
  while otherwise-identical modules on the same page worked fine. Two
  independent things had to be cleared before it resolved:
  - `wp-content/et-cache/` — Divi's generated static CSS files, keyed by
    page ID.
  - `wp_postmeta` rows with keys `_et_builder_module_features_cache`,
    `_et_dynamic_cached_shortcodes`, and `_et_dynamic_cached_attributes` —
    Divi's *computed shortcode/module-feature* cache, entirely separate from
    the CSS cache above. Clearing `et-cache/` alone did not fix it; both
    layers were stale independently.

  `restore.sh` clears both automatically on every run. Both are safe to
  clear — Divi regenerates each from the actual saved content on next page
  view, so this is a pure staleness fix, not a data change.

## Matching production's environment

Comparing WP Site Health's Info tab between a restored local site and the
real one (Tools → Site Health → Info, in wp-admin) surfaced real gaps beyond
the file-level fixups above — differences that don't just look untidy, they
can make local testing lie to you. Two are now built into
`docker-compose.yml`:

- **PHP version**: `wordpress` and `wpcli` are pinned to `php8.3-apache` /
  `cli-php8.3` to match this site's actual production PHP version (8.3.32).
  Duplicator's own install validation flags a PHP version mismatch as a soft
  warning on every restore if this drifts — don't just click past it; update
  the image tag to match instead. Check your own site's version via Site
  Health or your host's PHP manager, since it'll differ site to site.
- **PHP resource limits**: production ran with dramatically higher
  `memory_limit` (512M vs Docker's 128M default), `max_input_vars` (10000 vs
  1000), and `upload_max_filesize`/`post_max_size` (1024M vs 2M/8M).
  `max_input_vars` is the one most likely to bite silently — a Divi Builder
  page with enough modules can exceed a low limit and have fields dropped on
  save with no visible error, which looks exactly like a real Divi bug when
  it's actually a local-only artifact. `php-overrides.ini` (mounted into
  both containers at `/usr/local/etc/php/conf.d/zz-overrides.ini`) sets
  these to match; edit that file if your own site's production values
  differ.
- **Database engine version**: `db` is on `mysql:8.4` rather than `8.0`, to
  track closer to whatever version your host actually runs (Duplicator's
  validation output names it explicitly, e.g. "host database engine was
  Percona 8.4.7" for this site). Note that many hosts run **Percona Server**
  or **MariaDB**, not vanilla MySQL — both are wire-compatible drop-ins, so
  plain MySQL works fine for everyday use, but if you're chasing a
  database-specific bug it's worth knowing which one you're *not* actually
  testing against.

Deliberately **not** chased for parity, because the gap is expected/inherent
or the fidelity gain isn't worth the complexity:

- `https_status` (local is plain HTTP by design) and the Apache/mod_php vs.
  the source's Nginx+PHP-FPM SAPI difference.
- `WP_CACHE`/Redis being disabled locally — no Redis/Valkey container is set
  up, so the site correctly falls back to file-based caching. Only worth
  addressing if you're specifically debugging object-cache behavior.
- Server architecture/kernel (Docker Desktop's VM vs. a real host) and a
  `wordpress_size` accounting mismatch in Site Health that didn't correspond
  to any actually-missing content when checked.
- `DB_CHARSET` in `wp-config.php`: this site's production value is the
  legacy `utf8` even though its tables are declared `utf8mb4` — a known class
  of hosting misconfiguration, and coincidentally adjacent to the exact
  charset bug this whole restore approach was built to avoid (see above).
  The restored site's `utf8mb4` is more correct than production's own
  constant; don't "fix" it to match.

## Local development

This stack isn't just a restore-and-look-at-it tool — `./wordpress` is a real,
editable WordPress install, and `wpcli` is there so you can drive it like a
normal local dev environment.

### Using wp-cli

`./wp-cli.sh` wraps `docker compose exec wpcli wp`, so you don't need to
retype `--path=/var/www/html` (the container's docroot isn't wp-cli's
default working directory) and `--allow-root` (the container runs as root,
which wp-cli refuses by default) on every call, and it works from any
directory (it resolves its own location, same as `restore.sh`):

```bash
./wp-cli.sh <command>
```

It passes a real TTY through when you're running it interactively, so
`./wp-cli.sh shell` (the interactive PHP REPL) and anything that prompts for
confirmation work normally; piped/non-interactive usage is unaffected
either way. If you'll be typing this a lot, alias it:

```bash
alias wpcli='./wp-cli.sh'
```

Then it's just `wpcli plugin list`, `wpcli theme activate twentytwentyfive`,
etc. Some commands you'll actually reach for:

| Task | Command |
|------|---------|
| List / activate / deactivate plugins | `./wp-cli.sh plugin list`, `./wp-cli.sh plugin activate <slug>` |
| List / switch themes | `./wp-cli.sh theme list`, `./wp-cli.sh theme activate <slug>` |
| Read or change an option | `./wp-cli.sh option get siteurl`, `./wp-cli.sh option update blogname "New Name"` |
| Patch one key inside a serialized option (e.g. Divi's `et_divi`) | `./wp-cli.sh option patch update et_divi <key> <value>` |
| Flush rewrite rules after a permalink-affecting change | `./wp-cli.sh rewrite flush` |
| Flush the object cache | `./wp-cli.sh cache flush` |
| One-off SQL | `./wp-cli.sh db query "SELECT ID, post_title FROM wp_posts LIMIT 5"` |
| Dump the current DB (e.g. before trying something risky) | `./wp-cli.sh db export /var/www/html/wp-content/snapshot.sql` |
| List / reset users | `./wp-cli.sh user list`, `./wp-cli.sh user update <login> --user_pass=<temp>` |
| Search-replace across all tables (serialization-safe) | `./wp-cli.sh search-replace 'http://localhost:8080' 'http://localhost:9090' --all-tables` |

`wp-cli`'s own docs (`./wp-cli.sh help <command>`, or https://developer.wordpress.org/cli/commands/)
cover everything else — this table is just the "reach for this constantly"
subset. (All of the above still work as `wpcli <command>` if you set up the
alias mentioned above.)

### Editing files directly

`./wordpress` is a bind mount, not something copied into the container at
build time — edit a theme file, a plugin, `wp-config.php`, anything, in
your normal editor on the host, and the change is live immediately (PHP is
interpreted per-request; there's nothing to rebuild or restart). This is
the same mechanism that lets `restore.sh` and the cleanup scripts manipulate
site files directly from the host side throughout this whole project.

### Changes don't survive the next restore — plan accordingly

`restore.sh` is fully destructive by design (see the warning at the top of
the script): every run wipes `./wordpress` and the database volume and
rebuilds from the archive you point it at. That means anything you do
locally — wp-cli commands, hand-edited files, plugin installs, content
changes — is gone the next time you restore, unless you've captured it
somewhere first. If you want to keep local changes:

- **For a new restorable snapshot** (so you don't have to redo manual work,
  or want to hand it off): use the Duplicator *plugin* (still installed and
  active on the restored site) to build a fresh `installer.php` +
  `*_archive.zip` pair from wp-admin → Duplicator → Packages → Create New.
  Drop that pair under `duplicator-staging/` and `restore.sh` treats it like
  any other backup.
- **For a lighter DB-only checkpoint**: `wpcli db export - > snapshot.sql`
  (or write straight into `wp-content/`, which is already on the host via
  the bind mount).
- **For code changes you're actually building** (a theme edit, a config
  tweak): just keep them in your own version control, same as any other
  project — `wordpress/` itself is gitignored precisely because it's
  meant to be disposable/regenerated, not the source of truth.

## Files in this project

| File | Purpose |
|------|---------|
| `restore.sh` | The whole restore, end to end. Start here. |
| `wp-cli.sh` | Wrapper around `docker compose exec wpcli wp` — see "Local development". |
| `dup_installer_automate.py` | Drives the Duplicator wizard over HTTP. Called by `restore.sh`; can be run standalone: `python3 dup_installer_automate.py <url> <db_host> <db_name> <db_user> <db_pass>`. |
| `docker-compose.yml` | `db` (MySQL), `wordpress` (Apache/PHP), `wpcli` (idle sidecar for ad-hoc `wp` commands — see "Local development"), `phpmyadmin`. Image tags are pinned to match this site's production PHP/MySQL versions — see "Matching production's environment". |
| `php-overrides.ini` | PHP limits (`memory_limit`, `upload_max_filesize`, `max_input_vars`, etc.) mounted into both `wordpress` and `wpcli` to match production. |
| `.env` / `.env.example` | DB credentials + table prefix. `restore.sh` writes the table prefix automatically; everything else you can edit by hand. |
| `duplicator-staging/` | Where backup pairs (`*installer.php` + `*_archive.zip`, either naming convention) live. Not touched by `restore.sh` — only read from. |
| `wordpress/` | The live site's docroot (bind-mounted into the container). Fully replaced on every `restore.sh` run. |

## Troubleshooting

- **Script fails mid-wizard with a Duplicator error message**: that's
  `dup_installer_automate.py` surfacing whatever `installer.php` itself
  reported — read the message, it's usually specific (bad DB credentials,
  disk space, PHP extension missing).
- **Site 500s after a successful restore**: almost always the external
  hosting-config include (see above) if the fixup step didn't match for some
  reason. Check `wordpress/wp-config.php` directly.
- **Site looks like a fresh WordPress install** (setup wizard instead of the
  site): table prefix mismatch. Check `WP_TABLE_PREFIX` in `.env` matches the
  prefix on the tables in phpMyAdmin.
- **Want to poke at the DB directly**: `./wp-cli.sh <command>` (see "Using
  wp-cli" above), or phpMyAdmin at http://localhost:8081.
- **Plugins/Themes page shows things you don't recognize** (e.g. Akismet,
  Hello Dolly, extra default themes): stock files from the base Docker image
  that shouldn't be there — see "Known post-restore fixups" above.
  `restore.sh` removes these automatically; if you're looking at a site
  restored before this fix existed, compare file dates against the rest of
  `wp-content/plugins`/`themes` (`ls -la`) — anything with an old,
  out-of-place timestamp is stock clutter and safe to delete.
- **Some content/modules look visually broken with no console errors** (e.g.
  an image stuck invisible, an icon not showing, styling that doesn't match):
  suspect stale Divi cache before anything else — see "Stale Divi cache" in
  "Known post-restore fixups" above. `restore.sh` clears both cache layers
  automatically now; if you're looking at a site restored before this fix
  existed, or the issue persists after a fresh restore, clear manually:
  `rm -rf wordpress/wp-content/et-cache/*` and delete the
  `_et_builder_module_features_cache` / `_et_dynamic_cached_shortcodes` /
  `_et_dynamic_cached_attributes` rows from `wp_postmeta` for the affected
  post ID.
- **"Usage: ..." error**: both an archive and an installer are required —
  either as two explicit paths, or as a directory containing exactly one of
  each. There's no default location `restore.sh` falls back to.
- **"No `*_archive.zip`/`*installer.php` found in directory" error**
  (directory form): the folder you pointed at doesn't actually contain that
  file. Check you copied both files from the same Duplicator export, not
  just the archive.
- **"Multiple `*_archive.zip`/`*installer.php` files found" error**
  (directory form): more than one candidate in that folder, and `restore.sh`
  won't guess which one you meant. Switch to the explicit-path form and name
  the exact files.
