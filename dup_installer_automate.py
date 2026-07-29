#!/usr/bin/env python3
"""
Drive Duplicator's installer.php wizard over HTTP, without a browser.

Reverse-engineered from dup-installer's own source (ctrls/classes/class.ctrl.ajax.php,
src/Core/Params/PrmMng.php, templates/default/scripts/modules/package-deploy.php):

  - Every AJAX call is a POST to installer.php with ctrl_action=ajax, ajax_action=<name>,
    ajax_csrf_token=<token>, plus action-specific fields.
  - Tokens are 64-char uppercase hex strings embedded as JS constants in the initial page
    HTML, stored server-side in a *file* (dup-installer-csrf__<hash>.txt) rather than a PHP
    session - so one GET is enough to collect every token needed for the whole run.
  - templates/default/scripts/modules/package-deploy.php's `oneStepDeploy` is the exact
    sequence Basic-mode "Next" uses: sparam_s1 -> extract -> dbinstall -> webupdate ->
    finalpre -> finalafter. We add autoclean afterwards so Duplicator deletes its own
    installer files server-side (same as checking "auto delete installer files").
  - extract/dbinstall/webupdate are chunked for large archives/dumps and must be re-posted
    (same token) until they report completion.

Usage:
  dup_installer_automate.py <base_url> <db_host> <db_name> <db_user> <db_pass>
"""
import json
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from http.cookiejar import CookieJar

TOKEN_RE = r"[A-F0-9]{64}"


class InstallerError(Exception):
    pass


def make_opener():
    return urllib.request.build_opener(urllib.request.HTTPCookieProcessor(CookieJar()))


def http_get(opener, url):
    with opener.open(url, timeout=30) as resp:
        return resp.read().decode("utf-8", errors="replace")


def http_post(opener, url, fields):
    data = urllib.parse.urlencode(fields).encode("utf-8")
    req = urllib.request.Request(
        url, data=data, headers={"Content-Type": "application/x-www-form-urlencoded"}
    )
    with opener.open(req, timeout=120) as resp:
        body = resp.read().decode("utf-8", errors="replace")
    try:
        return json.loads(body)
    except json.JSONDecodeError as e:
        raise InstallerError(f"Non-JSON response (first 300 chars): {body[:300]}") from e


def bootstrap(opener, base_url):
    """installer.php's first response is just a bootstrap page that JS auto-submits
    a hidden form (ctrl_action=ctrl-step1, step_action=init) to dup-installer/main.installer.php,
    which returns the real wizard HTML. Replicate that submit directly."""
    html = http_get(opener, base_url + "/installer.php")
    action_m = re.search(r"<form[^>]*action='([^']+)'", html)
    if not action_m:
        # Already got the real wizard page (e.g. re-run after bootstrap already happened)
        return html
    action_url = action_m.group(1)
    fields = dict(re.findall(r"<input type='hidden' name='([^']+)' value='([^']*)'", html))
    data = urllib.parse.urlencode(fields).encode("utf-8")
    req = urllib.request.Request(
        action_url, data=data, headers={"Content-Type": "application/x-www-form-urlencoded"}
    )
    with opener.open(req, timeout=30) as resp:
        return resp.read().decode("utf-8", errors="replace")


def extract_token(html, action):
    # Tokens are assigned right after their action name is assigned to a sibling JS var,
    # e.g. `let setParamAction = "sparam_s1"; let setParamToken = "AB12...";`
    m = re.search(r'"' + re.escape(action) + r'"\s*;[\s\S]{0,300}?"(' + TOKEN_RE + r')"', html)
    if not m:
        raise InstallerError(f"Could not find CSRF token for action '{action}' in installer page")
    return m.group(1)


def strip_tags(html):
    return re.sub(r"<[^>]+>", " ", html or "").strip()


def ajax(opener, base_url, action, token, extra_fields):
    fields = {"ctrl_action": "ajax", "ajax_action": action, "ajax_csrf_token": token}
    fields.update(extra_fields)
    result = http_post(opener, base_url + "/dup-installer/main.installer.php", fields)
    if not result.get("success"):
        msg = result.get("message", "unknown error")
        pre = strip_tags((result.get("errorContent") or {}).get("pre", ""))
        raise InstallerError(f"Action '{action}' failed: {msg}\n{pre}")
    return result.get("actionData")


def main():
    if len(sys.argv) != 6:
        print(f"Usage: {sys.argv[0]} <base_url> <db_host> <db_name> <db_user> <db_pass>", file=sys.stderr)
        return 1
    base_url, db_host, db_name, db_user, db_pass = sys.argv[1:6]
    base_url = base_url.rstrip("/")

    opener = make_opener()

    print("==> Loading installer.php to collect CSRF tokens")
    html = bootstrap(opener, base_url)

    actions = ["sparam_s1", "validate", "extract", "dbinstall", "webupdate", "finalpre", "finalafter", "autoclean"]
    tokens = {a: extract_token(html, a) for a in actions}

    print("==> Submitting database connection details (sparam_s1)")
    s1_fields = {
        "view_mode": "basic",
        "dbaction": "empty",
        "dbhost": db_host,
        "dbname": db_name,
        "dbuser": db_user,
        "dbpass": db_pass,
        "accept-warnings": "1",
    }
    data = ajax(opener, base_url, "sparam_s1", tokens["sparam_s1"], s1_fields)
    if not data.get("isValid"):
        raise InstallerError("sparam_s1 rejected: " + strip_tags(data.get("nextStepMessagesHtml", "")))

    print("==> Validating (sets server-side 'validated' flag required by extract)")
    data = ajax(opener, base_url, "validate", tokens["validate"], {})
    if data.get("mainLevel", 0) <= 0:
        raise InstallerError("Validation failed (mainLevel <= FAIL): " + strip_tags(json.dumps(data)[:500]))

    print("==> Extracting archive")
    while True:
        data = ajax(opener, base_url, "extract", tokens["extract"], {})
        pct = data.get("perc", "?")
        pas = data.get("pass")
        print(f"    {pct}%")
        if pas == 1:
            break
        if pas != -1:
            raise InstallerError(f"Unexpected extraction pass value: {pas}")

    print("==> Importing database")
    while True:
        data = ajax(opener, base_url, "dbinstall", tokens["dbinstall"], {})
        if data.get("is_error"):
            raise InstallerError("DB install error: " + data.get("error_msg", "unknown"))
        print(f"    {data.get('perc', '?')}% ({data.get('queryOffset', '?')})")
        if not data.get("continue_chunking") and data.get("pass"):
            break

    print("==> Rewriting URLs/paths")
    while True:
        data = ajax(opener, base_url, "webupdate", tokens["webupdate"], {})
        step3 = data.get("step3", {})
        print(f"    {step3.get('progress_perc', '?')}%")
        if step3.get("chunk") != 1:
            break
        if step3.get("pass") == 1:
            break

    print("==> Running final tests")
    ajax(opener, base_url, "finalpre", tokens["finalpre"], {})
    ajax(opener, base_url, "finalafter", tokens["finalafter"], {})

    print("==> Cleaning up installer files (server-side)")
    ajax(opener, base_url, "autoclean", tokens["autoclean"], {"auto-delete": "1"})

    print("==> Installer wizard complete")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except InstallerError as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(1)
    except urllib.error.URLError as e:
        print(f"ERROR: HTTP request failed: {e}", file=sys.stderr)
        sys.exit(1)
