#!/bin/sh
# Builds compiler_sites (links the compiler; installs the compiler's
# shards into tools/macros/diff/lib/ first). RELEASE=0: debug build
# (~1 min instead of several, but type-checks several times slower).
#
#   tools/macros/diff/build.sh [OUT]       (default tools/macros/diff/out/compiler_sites)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${1:-"$here/out/compiler_sites"}
mkdir -p "$(dirname "$out")"
cd "$here"
[ -d lib/markd ] && [ -d lib/reply ] && [ -d lib/sanitize ] || shards install >&2
if [ "${RELEASE:-1}" = 1 ]; then
  crystal build --release compiler_sites.cr -o "$out"
else
  crystal build compiler_sites.cr -o "$out"
fi
echo "$out"
