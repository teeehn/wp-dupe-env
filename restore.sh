#!/usr/bin/env bash
#
# Restore a Duplicator (duplicator.com) WordPress backup into the local Docker
# stack defined in docker-compose.yml, fully automatically - no browser, no
# manual clicks.
#
# How: dup_installer_automate.py drives installer.php's own AJAX wizard
# protocol directly over HTTP (reverse-engineered from dup-installer's PHP/JS
# source: ctrls/classes/class.ctrl.ajax.php, templates/default/scripts/modules/
# package-deploy.php). That's what actually does the database import and URL
# rewrite - not a raw `mysql` import.
#
# Why not a raw `mysql` import: a plain `mysql` client connection defaults to
# a latin1 charset, and Duplicator's SQL dump has no `SET NAMES utf8mb4`
# directive (it assumes its own installer will set the charset via mysqli
# before importing). Piping the dump through the CLI directly silently
# double-encodes every multi-byte UTF-8 character - not just visible text
# (dashes, curly quotes) but serialized PHP option arrays, whose byte-length
# prefixes desync and cause unserialize() to truncate the whole structure.
# That single bug can look like "the backup is missing settings" when the
# data was actually fine and the import corrupted it.
#
# Known post-install fixup: Duplicator preserves custom wp-config.php code
# from the original site, including (on some managed WordPress hosts) a
# `require_once .../configs/wp-config-hosting.php` line pointing at a file
# that only exists on that host's infrastructure. This script strips that
# line if present; harmless no-op for backups from hosts that don't do this.
#
# Usage:
#   ./restore.sh <archive.zip> <installer.php> [local-url]
#   ./restore.sh <directory-containing-both> [local-url]
#
# Both the archive and its matching installer file (Duplicator always
# produces them as a pair - names vary: plain "installer.php" or prefixed
# with the archive's own timestamp/hash, e.g.
# "20260801_teeehn_002_..._installer.php") are required. Pass them
# explicitly as two paths, or pass a directory containing exactly one of
# each and they're found automatically - ambiguous (zero or multiple
# matches of either) errors out rather than guessing. local-url is always
# the last, optional argument and defaults to http://localhost:8080.
#
# WARNING: this resets the local stack — it runs `docker compose down -v`,
# wiping the MySQL data volume, and replaces ./wordpress with just the
# installer + archive so the wizard can do a clean import. It only touches
# this project's local Docker containers/volumes, never anything remote.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

USAGE="Usage: $0 <archive.zip> <installer.php> [local-url]
   or: $0 <directory-containing-both> [local-url]"

ARG1="${1:-}"
ARG2="${2:-}"
ARG3="${3:-}"

if [[ -z "$ARG1" ]]; then
  echo "$USAGE" >&2
  exit 1
fi

# find_one <dir> <-iname pattern> <label> - print the single match on stdout,
# or error out (zero or multiple matches) rather than guessing which to use.
find_one() {
  local dir="$1" pattern="$2" label="$3"
  local match="" count=0 candidate
  while IFS= read -r candidate; do
    [[ -z "$candidate" ]] && continue
    count=$((count + 1))
    [[ -z "$match" ]] && match="$candidate"
  done < <(find "$dir" -maxdepth 1 -iname "$pattern" 2>/dev/null)

  if [[ "$count" -eq 0 ]]; then
    echo "No $label found in directory: $dir" >&2
    exit 1
  elif [[ "$count" -gt 1 ]]; then
    echo "Multiple $label files found in $dir — pass the archive and installer paths explicitly instead:" >&2
    echo "  $0 <archive.zip> <installer.php> [local-url]" >&2
    exit 1
  fi
  echo "$match"
}

if [[ -d "$ARG1" ]]; then
  ARCHIVE=$(find_one "$ARG1" "*_archive.zip" "*_archive.zip")
  INSTALLER=$(find_one "$ARG1" "*installer.php" "*installer.php")
  LOCAL_URL="${ARG2:-http://localhost:8080}"
else
  ARCHIVE="$ARG1"
  INSTALLER="$ARG2"
  LOCAL_URL="${ARG3:-http://localhost:8080}"

  if [[ -z "$INSTALLER" ]]; then
    echo "$USAGE" >&2
    exit 1
  fi
  if [[ ! -f "$ARCHIVE" ]]; then
    echo "Archive not found: $ARCHIVE" >&2
    exit 1
  fi
  if [[ ! -f "$INSTALLER" ]]; then
    echo "Installer not found: $INSTALLER" >&2
    exit 1
  fi
fi

echo "==> Using archive:   $ARCHIVE"
echo "==> Using installer: $INSTALLER"

SQL_ENTRY=$(unzip -l "$ARCHIVE" | awk '{print $4}' | grep -E '^dup-installer/dup-database.*\.sql$' | head -n1 || true)
if [[ -z "$SQL_ENTRY" ]]; then
  echo "Could not find a dup-installer/dup-database*.sql entry in $ARCHIVE — is this a Duplicator archive?" >&2
  exit 1
fi

echo "==> Detecting table prefix and original site URL"
read -r TABLE_PREFIX ORIGINAL_URL <<PAIR
$(unzip -p "$ARCHIVE" "$SQL_ENTRY" | python3 -c '
import re, sys
sql = sys.stdin.read()
m = re.search(r"CREATE TABLE `([a-zA-Z0-9_]+)options`", sql)
prefix = m.group(1) if m else "wp_"
m2 = re.search(r"'"'"'siteurl'"'"',\s*'"'"'([^'"'"']*)'"'"'", sql)
url = m2.group(1) if m2 else ""
print(prefix, url)
')
PAIR

TABLE_PREFIX="${TABLE_PREFIX:-wp_}"
echo "    table prefix : $TABLE_PREFIX"
echo "    original url : ${ORIGINAL_URL:-<not found>}"

echo "==> Resetting local stack (containers + volumes)"
docker compose down -v --remove-orphans >/dev/null 2>&1 || true
rm -rf wordpress db-import
mkdir -p wordpress db-import

echo "==> Staging installer + archive in ./wordpress (empty otherwise, so the wizard does a clean extract)"
cp "$INSTALLER" wordpress/installer.php
cp "$ARCHIVE" wordpress/

echo "==> Writing .env"
if [[ ! -f .env ]]; then
  cp .env.example .env
fi
if grep -q '^WP_TABLE_PREFIX=' .env; then
  sed -i.bak "s/^WP_TABLE_PREFIX=.*/WP_TABLE_PREFIX=${TABLE_PREFIX}/" .env && rm -f .env.bak
else
  echo "WP_TABLE_PREFIX=${TABLE_PREFIX}" >> .env
fi

# shellcheck disable=SC1091
source .env

echo "==> Starting docker compose stack"
docker compose up -d db wordpress phpmyadmin wpcli

echo "==> Waiting for the webserver to respond"
for i in $(seq 1 30); do
  if curl -fsS -o /dev/null "$LOCAL_URL/installer.php"; then
    break
  fi
  sleep 2
done

echo "==> Running the installer wizard (no browser needed)"
python3 "$SCRIPT_DIR/dup_installer_automate.py" "$LOCAL_URL" db "$DB_NAME" "$DB_USER" "$DB_PASSWORD"

echo "==> Fixing wp-config.php (stripping host-specific hosting-config include, if present)"
sed -i.bak "/wp-config-hosting\.php/d" wordpress/wp-config.php && rm -f wordpress/wp-config.php.bak

echo "==> Clearing Divi's cached CSS and per-page shortcode computation"
# The archive ships whatever cache Divi had computed at backup time. If page
# content changed after that cache was generated (e.g. edited shortly before
# the backup was taken), the cache can be stale relative to the actual saved
# content. This isn't cosmetic: it can make specific modules (icons, entrance
# animations, etc.) silently render wrong - no errors anywhere, since it's a
# cache-vs-content mismatch, not a bug in the content itself. There are two
# independent cache layers, both need clearing:
#   - wp-content/et-cache/: generated static CSS files, per page ID.
#   - wp_postmeta: per-post computed shortcode/module-feature data, which
#     Divi keys separately from the CSS and doesn't get cleared by deleting
#     et-cache/ alone.
# Both are safe to clear - Divi regenerates each automatically on next view.
rm -rf wordpress/wp-content/et-cache/*
docker compose exec -T db mysql -u root -p"${DB_ROOT_PASSWORD}" "${DB_NAME}" -e "
  DELETE FROM ${TABLE_PREFIX}postmeta
  WHERE meta_key IN ('_et_builder_module_features_cache', '_et_dynamic_cached_shortcodes', '_et_dynamic_cached_attributes');
" 2>&1 | grep -v "Using a password" || true

echo "==> Cleaning up installer files"
rm -rf wordpress/dup-installer wordpress/installer.php
rm -f wordpress/*archive.zip wordpress/dup-installer-bootlog__*.txt 2>/dev/null || true

echo "==> Removing stock plugins/themes bundled by the base WordPress image but not part of this site"
# The wordpress:*-apache image pre-seeds an empty webroot with a full stock
# WordPress release (default plugins like Akismet/Hello Dolly, default themes)
# before installer.php ever runs. Duplicator's extraction overwrites anything
# the real archive contains but doesn't delete what it doesn't mention, so
# these leftovers just sit there unused. Diff against the archive's own file
# listing rather than hardcoding names, since the exact stock bundle varies
# by image version.
REAL_PLUGINS=$(unzip -l "$ARCHIVE" | grep -oE 'wp-content/plugins/[^[:space:]]+' | sed -E 's#wp-content/plugins/([^/]+).*#\1#' | sort -u)
REAL_THEMES=$(unzip -l "$ARCHIVE" | grep -oE 'wp-content/themes/[^[:space:]]+' | sed -E 's#wp-content/themes/([^/]+).*#\1#' | sort -u)

for entry in wordpress/wp-content/plugins/*; do
  [[ -e "$entry" ]] || continue
  name=$(basename "$entry")
  if ! grep -qxF "$name" <<< "$REAL_PLUGINS"; then
    echo "    removing stray plugin: $name"
    rm -rf "$entry"
  fi
done

for entry in wordpress/wp-content/themes/*; do
  [[ -e "$entry" ]] || continue
  name=$(basename "$entry")
  if ! grep -qxF "$name" <<< "$REAL_THEMES"; then
    echo "    removing stray theme: $name"
    rm -rf "$entry"
  fi
done

echo "==> Verifying site"
STATUS=$(curl -fsS -o /dev/null -w '%{http_code}' "$LOCAL_URL" || echo "000")
if [[ "$STATUS" == "200" ]]; then
  echo "    site responded 200 OK at $LOCAL_URL"
else
  echo "    warning: site responded with HTTP $STATUS at $LOCAL_URL — check: docker compose logs wordpress" >&2
  exit 1
fi

echo ""
echo "Done."
echo "  WordPress : $LOCAL_URL"
echo "  phpMyAdmin: http://localhost:8081"
