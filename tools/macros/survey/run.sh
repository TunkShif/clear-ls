#!/bin/sh
# Runs the macro survey: builds the extractor, lists the corpus files,
# extracts one JSON record per macro / inline macro code / call, and
# aggregates them into report.txt. Everything is written to OUT_DIR
# (default tools/macros/survey/out/, gitignored).
#
#   tools/macros/survey/run.sh [CORPUS_DIR [OUT_DIR]]
#
# CORPUS_DIR defaults to tools/macros/survey/corpus/ (fetch.sh). The
# stdlib and compiler sources are the last CRYSTAL_PATH entry of the
# `crystal` on PATH. Groups: `stdlib` (without src/compiler), `compiler`,
# and one per corpus directory. Nested lib/ directories are left out.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
corpus=$(cd "${1:-"$here/corpus"}" && pwd)
out=${2:-"$here/out"}
mkdir -p "$out"
src=$(crystal env CRYSTAL_PATH | tr ':' '\n' | tail -n 1)
src=$(cd "$src" && pwd)

crystal build --release "$here/extract.cr" -o "$out/extract"
{
  find "$src" -type f -name '*.cr' -not -path "$src/compiler/*" | sed 's/^/stdlib\t/'
  find "$src/compiler" -type f -name '*.cr' | sed 's/^/compiler\t/'
  for d in "$corpus"/*/; do
    d=${d%/}
    find "$d" -type f -name '*.cr' -not -path "$d/lib/*" | sed "s|^|$(basename "$d")\t|"
  done
} | sort > "$out/files.tsv"
"$out/extract" < "$out/files.tsv" > "$out/records.jsonl" 2> "$out/extract.err"
python3 "$here/aggregate.py" "$out/records.jsonl" "$src" "$corpus" > "$out/report.txt"
echo "$out/report.txt"
