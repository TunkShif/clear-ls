#!/bin/sh
# Runs one headless Neovim real-editor E2E check: tools/nvim/NAME.lua against
# a fresh copy of tools/fixtures/NAME in a temp dir.
#
#   tools/nvim/run.sh NAME          (or: make nvim-check NVIM_CHECKS=NAME)
#
# Optional env vars:
#   LSP_SERVER_NAME   server display name (default: clear-ls)
#   LSP_CMD_JSON      JSON array for cmd, e.g. '["crystalline","--stdio"]'
#   NVIM_REPORT_JSON  path to write structured JSON check results
set -eu
name=$1
repo=$(cd "$(dirname "$0")/../.." && pwd)
fixture="$repo/tools/fixtures/$name"
script="$repo/tools/nvim/$name.lua"
[ -d "$fixture" ] && [ -f "$script" ] || { echo "unknown check: $name" >&2; exit 2; }
# On macOS $TMPDIR is under the /var -> /private/var symlink (kept on purpose:
# the server must match a workspace folder to buffers Neovim names by real path).
tmp=${TMPDIR:-/tmp}
work=$(mktemp -d "${tmp%/}/clear-ls-$name.XXXXXX")
trap 'rm -rf "$work"' EXIT
cp -R "$fixture/." "$work/"
rm -rf "$work/.clear-ls"
cd "$work"
export CLEAR_LS_CACHE_DIR="$work/.global-cache"
# GNU timeout; macOS has none by default (coreutils' gtimeout, else perl:
# the alarm survives exec).
with_timeout() {
  if command -v timeout >/dev/null 2>&1; then timeout "$@"
  elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$@"
  else perl -e 'alarm shift; exec @ARGV' "$@"
  fi
}
CLEAR_LS_ROOT=$repo CLEAR_LS_WORK=$work CLEAR_LS_LOG=$work/lsp.log \
  with_timeout "${NVIM_TIMEOUT:-120}" "${NVIM:-nvim}" --clean --headless -n -c "luafile $script"
