#!/bin/sh
# Installs the dependencies the corpus shards' specs need, so that
# tools/macros/diff/run.py can type-check them:
#
#   tools/macros/diff/setup.sh [CORPUS_DIR]   (default tools/macros/survey/corpus/)
#
# `shards install` in each shard, one at a time (parallel runs share the
# shards cache and fail). The Athena components are split from the Athena
# monorepo, whose root declares `athena-spec`; it is cloned into each
# component's lib/ at the commit below.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
corpus=$(cd "${1:-"$here/../survey/corpus"}" && pwd)
ATHENA_SPEC=d63b969dafbd654dc72cfb798f83d959a6929cd6

for d in "$corpus"/*/; do
  d=${d%/}
  [ -f "$d/shard.yml" ] || continue
  printf '%s: ' "$(basename "$d")" >&2
  if (cd "$d" && shards install --skip-postinstall --skip-executables > /dev/null 2>&1); then
    echo ok >&2
  else
    echo "shards install failed" >&2
  fi
  case $(basename "$d") in
  athena-framework--*)
    if [ ! -d "$d/lib/athena-spec" ]; then
      mkdir -p "$d/lib"
      git clone -q https://github.com/athena-framework/spec.git "$d/lib/athena-spec"
      git -C "$d/lib/athena-spec" checkout -q "$ATHENA_SPEC"
    fi
    ;;
  esac
done
