#!/usr/bin/env bash
#
# Thin wrapper around `docker compose exec wpcli wp`, so you can run wp-cli
# commands against the restored site without retyping --path/--allow-root
# every time.
#
# Usage:
#   ./wp-cli.sh <wp-cli command and args>
#
# Examples:
#   ./wp-cli.sh plugin list
#   ./wp-cli.sh option get siteurl
#   ./wp-cli.sh shell
#
# Requires the stack to already be up (`restore.sh` starts `wpcli`) - this
# only execs into the already-running container, it doesn't start anything.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Only disable the pseudo-TTY when stdin isn't actually a terminal (piped
# input, non-interactive/CI usage). A real terminal keeps it, so interactive
# commands like `wp shell` and confirmation prompts still work.
TTY_FLAG=()
if [[ ! -t 0 ]]; then
  TTY_FLAG=(-T)
fi

exec docker compose exec "${TTY_FLAG[@]}" wpcli wp --path=/var/www/html --allow-root "$@"
