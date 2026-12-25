#!/bin/sh
# Prints the build id baked into ClearLS::Cache::BUILD_ID at compile time:
#   src-<digest of src/>+ts-<grammar commit>
#
# The digest covers the contents of every file under `src/` (committed or
# not), so packs survive a commit that does not change the analyzer (docs,
# specs, tools) and a work-in-progress build never reads another build's
# packs. The grammar commit is in it too: a grammar change changes every
# parse. The Crystal version is not here: the cache key carries it.
cd "$(dirname "$0")/../.." || exit 0
src=$( { find src -type f | LC_ALL=C sort | while read -r f; do printf '%s\n' "$f"; cat "$f"; done; } 2>/dev/null | cksum | cut -d' ' -f1)
grammar=$(git -C vendor/tree-sitter-crystal rev-parse --short=12 HEAD 2>/dev/null || echo unknown)
printf 'src-%s+ts-%s' "${src:-nogit}" "$grammar"
