#!/bin/sh
# Clones the pinned shards of the macro survey into CORPUS_DIR (default
# tools/macros/survey/corpus/, gitignored), one directory per repository
# named "owner--repo". Prints CORPUS_DIR.
#
#   tools/macros/survey/fetch.sh [CORPUS_DIR]
#
# SHARDS_CACHE_PATH: the shards cache to clone from (default
# ~/.cache/shards).
#
# These are the commits of the November 2026 survey
# (issue #25, section 4). The five shards of the
# `dorp` sample project are pinned to the release tags it used.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
dest=${1:-"$here/corpus"}
mkdir -p "$dest"

# The shards cache (bare clones made by `shards install`) is used when it
# has the repository; GitHub otherwise.
cache=${SHARDS_CACHE_PATH:-"$HOME/.cache/shards"}

fetch() { # owner/repo commit
  dir="$dest/$(echo "$1" | sed 's|/|--|')"
  if [ ! -d "$dir/.git" ]; then
    rm -rf "$dir"
    if [ -d "$cache/github.com/$1.git" ]; then
      git clone -q "$cache/github.com/$1.git" "$dir" >&2
    else
      git clone -q --filter=blob:none "https://github.com/$1.git" "$dir" >&2
    fi
  fi
  if [ "$(git -C "$dir" rev-parse HEAD)" != "$2" ]; then
    git -C "$dir" fetch -q --depth 1 origin "$2" >&2 || true
    git -C "$dir" checkout -q "$2" >&2
  fi
}

fetch athena-framework/clock 9b8350bd42f3757871513ce6f8661f30b6934f88
fetch athena-framework/console 19a7bc26c308742bedd89e6c2eac602cf6f9c7af
fetch athena-framework/contracts 470ebc7be2f475e57c639fd0a85231d29141df45
fetch athena-framework/dependency-injection ef1ee475f1b9c4ddd8ccbfc6405d89a4ab274706
fetch athena-framework/serializer 59fe37b5a0574af6438e53058228dd4690d96127
fetch crystal-ameba/ameba fcee88201feecc89318b2cc64b2b0b07af01a50e
fetch crystal-community/msgpack-crystal 4acaec3312683aea90ee8d0fe10f1e8fdf8f5fb7
fetch crystal-community/timecop.cr bf3334b408f1748647cd5ab348e245eb1fc69732
fetch crystal-i18n/i18n 9ac5d06aa8c828867d8730d4399c010307baaa54
fetch crystal-lang/crystal-db ec7b045b3e2cf5962c029bf676f238f812f40872
fetch crystal-lang/crystal-mysql 150846c8b6db78912f3245947b49a1e2856a5ec8
fetch crystal-lang/crystal-sqlite3 91f6c13d8f1df08f2659dfce7261ec9c40666302
fetch crystal-lang-tools/crystal-tree-sitter 1d46ca231a641b30b8e7fbbae7eba050f7717a9f
fetch elbywan/crystal-lsp d75dc7ed6d500d1140000c678bd10e04fa751106
fetch jgaskins/redis f5ae3c2ce4161256799281b6429fa74018cb71a7
fetch manastech/webmock.cr 68ff38bb61e89afdbac8631af39872dbd8ceba18
fetch martenframework/marten 9c29576b0259e39940017aace50ba1fcbdea5938
fetch naqvis/crystal-vips 0f4d3914985865a020168b0f48ece07416eeb459
fetch samueleaton/sentry e448ce83486f99ef016c311e10ec0cac805cded3
fetch spider-gazelle/bisect bbaf1bfc940db46366aa8662351e664ab3ff6f36
fetch spider-gazelle/priority-queue 664f0d00eff90bd342a2eed9bdccf12f91eb5d89
fetch will/crystal-pg 03106f952da6d278b1f30b3cba6c5ed93f392909
# `dorp` shards: di v0.1.3, kemal v1.15.0, radix v0.4.1,
# exception_page v0.5.0, backtracer.cr v1.2.4.
fetch omarluq/di ca6e34126f03da4a8f7cc6b0a62c1caa7c6fa7bd
fetch kemalcr/kemal 6ee3783c3bb3e2b08435615d34a916e90ea1d88c
fetch luislavena/radix e2e402fcaf2d06f124c9bd2801dfb169293ecb71
fetch crystal-loot/exception_page c8c83bc2d3a39709f58e51919d882e718a8ce8b6
fetch sija/backtracer.cr 98ca3ff7c5431bdd067cbbfcbd287462788fda98
# Web/ORM/i18n shards added for declaration-macro parity (#29, #49).
fetch luckyframework/habitat e3ace710b8ba8f1bc416ac8a593faff527807d2e
fetch wout/rosetta 20838fe9a2f87e1f9cb786e11982f798d3262e1b
fetch luckyframework/lucky 039d5e084a62613e74501a8e380932a3bb385850
fetch luckyframework/avram c58577941a68b4ebe510dbd801c6bcee92870ceb

echo "$dest"
