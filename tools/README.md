# tools

Scripts used during development. None of them are needed to build or run
clear-ls.

## Probes (`tools/probes/`)

Crystal programs that use the library directly. Build all of them with
`make probes` (release mode, into `bin/probes/`). Each file starts with a
usage comment.

| Probe | Use |
|---|---|
| `coverage ROOT PREFIX` | inference coverage of locals/block args in indexed files under PREFIX; slow defs. `SHOW=1`, `N=` |
| `completion_bench ROOT FILE [RUNS]` | per-keystroke `IDE::Completion#complete` latency across in-def `.` positions of `FILE` |
| `summary_blowup ROOT FILE LINE [REPEATS]` | summary computation count, hits, and time for the def at `FILE:LINE` (`REPEATS=2` measures warm cache) |
| `decl_diff ROOT [--entry FILE] [--flag FLAG]...` | declaration-level `DefMap` dump and rebuild timings for `macro_diff/decl_diff.py` |
| `macro_failures ROOT [--entry FILE] [--flag FLAG]... [--max-expansions N] [--top N] [--json]` | failed declaration-level macro expansions grouped by phase, normalized reason, and origin (works on uncompilable projects) |
| `facts_delta ROOT [--entry FILE] [--flag FLAG]... [--stdlib] [--top N] [--json]` | passive `CompilerFacts` delta telemetry grouping `missing_owner`, `missing_member` (macro/inline/hook span vs other), and `attached_body` gaps against a real compiler check |
| `macro_eval_batch FILE.cr` | evaluates top-level inline macros and macro calls in `FILE.cr` with `stdout_io` capture; used by `macro_parity/method_fuzz.py` and `ast_roundtrip.py` |
| `macro_book_probe ROOT [--flag FLAG]... FILE...` | runs declaration-level macro expansion on standalone fixtures capturing `{% puts %}` output, failures, and `DefMap` types/methods; used by `macro_parity/macro_book_diff.py` |
| `types_dump ROOT PREFIX` | every local's type as `file:line name type`; input for `types_diff.py` |
| `unknown_reasons ROOT PREFIX` | why locals stay unknown (unknown receiver, def without return type, ...) with samples |
| `hover_probe ROOT FILE` | hovers every named token of FILE through a real server; misses grouped by CST kind. `ALL=1`, `SHOW=1` |
| `cfg_all DIR` | builds the CFG of every def (crash check + timing) |
| `dump_cst_all FILE` | CST including anonymous tokens and field names |
| `refs_probe ROOT PREFIX` | call-resolution kinds over every body (what a reference index would contain), full-inference time, and name-filtered lookup cost (`NAMES=a,b`); `SHOW=Kind` samples |
| `startup ROOT [RUNS]` | startup split: detect, `Index#load` (walk / parse rounds / require resolution / word sets / trim), DefMap build. `WORKERS=n` |
| `mem_profile [ROOT] [INFER_FILES] [VFS_FILES]` | isolated per-component memory attribution (OS RSS/footprint, Boehm GC heap/live, libc `uordblks`, live `Syntax::Tree` count) |
| `type_marks ROOT FILE...` | clear-ls type of every `__t(expr)` marker, spelled like the compiler; used by `book_diff.py` |
| `macro_sites ROOT < sites.jsonl` | macro evaluator expansion and inferred type of each macro call site; used by `macro_diff/run.py` |

Example: `bin/probes/coverage $PWD $PWD/src`, or with the stdlib as PREFIX
(`crystal env CRYSTAL_PATH`).

## Scripts

| Script | Use |
|---|---|
| `types_diff.py BEFORE AFTER [N]` | regressions/improvements between two `types_dump` outputs |
| `lsp_bench.py` | stdio session against `bin/clear-ls` on this repo: semantic tokens, local definition/references/rename, hover timings |
| `book_diff.py [FILE...]` | compiler `typeof` vs clear-ls for the `__t` markers in `fixtures/book/` (examples from the Crystal 1.22 syntax & semantics book) |
| `gen_syntax.cr` | generates `src/clear_ls/syntax/kinds.cr` (`make syntax-gen`) |

## Load probes on an external project

`tools/external.sh` clones pinned external projects (Marten, 1955 indexed
files) into `tools/external/` (gitignored) and installs their shards.
The scripts use `tools/lsp_client.py` (warm-up off unless asked) and `bin/clear-ls` (`make
release` first; `CLEAR_LS_BIN` overrides). Memory is RSS on Linux and
physical footprint on macOS (`footprint -p`; RSS printed next to it).

| Script | Use |
|---|---|
| `soak.py [--specs N] [--searches N]` | index time and memory, memory after opening N specs, references cold/warm, hover p50/p99 while a references search runs, `$/cancelRequest`; prints `EXIT ok/FAIL` for the Phase 10 exit criteria |
| `warm.py` | Phase 11 criteria: cold vs warm start (persistent cache, temp global dir), first references after the background warm-up vs warm, memory; prints `EXIT ok/FAIL` |
| `sweep.py [--root DIR] [--seconds S] [--include-full] [--json OUT]` | random-position hover/definition/completion/... over source files: internal errors and timeouts (exit 1), p50/p95/p99/max per method, answers over 300 ms, optional JSON + memory/perf stats |
| `session_bench.py [--root DIR] [--warmup on\|off] [--cache warm\|cold\|off] [--json OUT] [--compare A B]` | 8-phase interactive editor session benchmark recording `clearLs/memoryStats` attribution and request latencies, with JSON diffing |

## Headless Neovim checks (`tools/nvim/`, `tools/fixtures/`)

`make nvim-check` builds the release binary and runs each check in turn
(each with its own temp global cache, `CLEAR_LS_CACHE_DIR`).
Run a single one with `tools/nvim/run.sh NAME` or `make nvim-check
NVIM_CHECKS=NAME`. `run.sh` copies `tools/fixtures/NAME/` to a temp dir, so
checks may edit and save files there, then runs `tools/nvim/NAME.lua` with
`nvim --clean --headless -n`. Checks print what they observe and don't
assert; read the output against the expectations below.

| Check | Fixture | Expect |
|---|---|---|
| `smoke` | `smoke/src/demo.cr` | typed hovers of locals/block args; member completion on inferred receivers; inlay hints (`11:40 : String?` after the `)`); stdlib definition; glob require hover lists `parts/a.cr parts/b.cr` |
| `calls` | `calls/src/demo.cr` | `IO#gets` overload narrowing (1 vs 4), signature help, named-arg completion, implementation, outgoing calls |
| `chains` | `chains/src/c.cr` | every collection-chain local typed (no `nil`); inferred return in def hover; `&.\|` completes `Item`'s methods (`discounted label name price` first) |
| `workspace` | `workspace/` (project + script + spec + nested project) | references of `sq.area` = `scripts/try.cr:3 spec/shapes_spec.cr:6 src/app.cr:8 src/shapes.cr:13`; `Square` definition in `src/shapes.cr` only (not `other/`); incoming `area_of`; subtypes `Circle Square`; `@side` rename; `area` rename edits app×3, shapes×3, try×1, shapes_spec×1; `puts` refused; hover during references answered first; cancelled job in the log; spec DSL hover (`Spec::Methods#describe`, `#it`, `Spec::Expectations#eq`) and `be_` completion; definition of alias `Shapes` at its use = `src/shapes.cr:24`; `Add require "../src/widget"` |
| `cache` | `cache/` (shard with a `{% for %}` method), run twice on one copy | pass 1 `cache: global 0/N, local 0/2, dirs 0/2`, then `compiler facts: 3 methods`; pass 2 `global N/N, local 2/2, dirs 1/2` (pass 1 added `.clear-ls/` to the root) and index under ~100 ms, facts restored before any check, hover `w : Int32` |
| `editing` | `editing/` (accessor, operator) | completions converted by Neovim's `vim.lsp.completion` and applied: `item.name`, `item.name = `, `items.each &.name = `, `item + `, `puts` (no `()`), `items.map { \|x\|  }` (cursor on `x`), `items.select` |
| `navigation` | `navigation/src/demo.cr` | through `vim.lsp.buf`: type definition of `p` = `demo.cr:1`, of `maybe` = `nil.cr:44, demo.cr:1`, of `label` = `string.cr:147`; declaration of `find` = `demo.cr:10`; `vim.lsp.buf.format({range})` on line 20 changes lines 19–22 only (`def b( y )` untouched), whole format then fixes line 24 |
| `annotations` | `annotations/src/demo.cr` | `[` in the trigger characters; typing `@[` (autotrigger) opens 16 annotations, `@[JSON::` gives `Field Serializable`, `xs = [` opens nothing; explicit `@[Link("m", pk` → `pkg_config:`, `@[JSON::Field(ke` → `key:`; hover `Raises`, `"m"` (`lib : String`, positional #1), `ldflags`, `emit_null` |
| `ffi` | `ffi/src/demo.cr` | hover `LibDemo.cos` at a use and its declaration, `LibC.strlen` (→ `UInt64`, `lib_c` target path), `raw : Pointer(Void)`, `Void`, a field setter, `sizeof`, a `$global`; definition `cos` = `demo.cr:6`, `strlen` = `string.cr:9`; references of field `y` = 12, 21; completion `LibDemo.` = `cos errno printf`, `LibC.strl` = `strlen`; signature help `printf(fmt : UInt8*, ...) : Int32` |
| `compiler` | `compiler/` (shard with target) | hover before the check, `@label : String` before the check (assignment rule), async diagnostic at 15:8, inlay hints `12: Int32 13: String` refreshed after the check, 1 diagnostic after `:e`, generated methods/ivars typed after it, cleared after fix+save, `compiler:` types for `twice`, `getter` expansion, formatting edit |
| `factbodies` | `factbodies/` (a `delegate` and a `{% for %}` method) | before the check `s` has no type; after it `s : Int32` (from `delegate`'s exported body), `w : Int32` (unannotated, from `{% for %}`), and the block arg `i : Int32` from the forwarding overload |

Shared helpers (`start`, `req`, `hover`, `set_line`, `finish`) are in
`tools/nvim/common.lua`. Every tool runs unchanged on Linux and macOS:
platform differences are handled inside them (RSS vs footprint,
`timeout`/`gtimeout`/perl, `ldd`/`otool`). On macOS the fixture copies
live under the `/var` → `/private/var` symlink on purpose (the server
must match a folder to buffers Neovim names by real path). A new phase adds a fixture directory and a script
with the same name.

## Grammar coverage (`tools/grammar/coverage.sh`)

`save` records the files that fail to parse (ERROR/MISSING) in the
stdlib (`make grammar-check`) and in `lib/` + `tools/external`
(`make grammar-check-ext`: Marten, Athena); `check` compares and exits 1
when a file that parsed before fails now. Used for every grammar change
(Phase 19).

## Macro survey (`tools/macro_survey/`)

Measures which macro-language features real Crystal code uses, for the
macro evaluation research (issue #25, section 4). Uses the compiler's own
parser, not tree-sitter.

| Script | Use |
|---|---|
| `fetch.sh [CORPUS_DIR]` | clones the 27 pinned shards into `tools/macro_survey/corpus/` (gitignored), from the shards cache when it has them (`SHARDS_CACHE_PATH`, default `~/.cache/shards`), else GitHub |
| `run.sh [CORPUS_DIR [OUT_DIR]]` | builds `extract.cr`, extracts the stdlib, compiler and corpus into `records.jsonl`, writes `report.txt` (default `tools/macro_survey/out/`, gitignored); ~45 s |
| `extract.cr` | `group<TAB>path` lines on stdin → one JSON record per macro definition, inline macro code and call |
| `aggregate.py RECORDS [CRYSTAL_SRC CORPUS_DIR]` | the report tables: tiers T0–T3 per macro, inline code, call sites, most-used methods and macros, examples. The tier rules are at the top of the file |

## Macro evaluator vs compiler (`tools/macro_diff/`)

Issue #25: for every macro call in value position found by the
macro survey, compares the clear-ls expansion and the call's type with
the compiler's. The compiler side links the compiler as a library and
type-checks each program once (the compiler itself for stdlib/compiler
calls; each shard's specs for the shard's calls).

| Script | Use |
|---|---|
| `setup.sh [CORPUS_DIR]` | `shards install` in each corpus shard (one at a time) plus `athena-spec` for the Athena components |
| `build.sh [OUT]` | builds `compiler_sites.cr` (installs the compiler's shards into `tools/macro_diff/lib/` first); release ~10 min, `RELEASE=0` ~1 min |
| `compiler_sites.cr` | `sites ENTRY.cr... < sites.jsonl`: expansions and types of the macro calls at the sites; `normalize`: parse and print texts with the compiler's parser |
| `run.py [--only P,...] [--show N]` | runs both sides per program and writes `out/report.txt` (per program, tier, macro; failure kinds; examples) and `out/results.jsonl`; ~5 min |

Results and findings: `docs/dev/macro-diff.md`.

Order: `macro_survey/fetch.sh`, `macro_survey/run.sh`, `macro_diff/setup.sh`,
`macro_diff/build.sh`, `make bin/probes/macro_sites`, `macro_diff/run.py`.

## Macro parity (`tools/macro_parity/`)

Issue #49: systematic parity checks comparing clear-ls's macro layer
against the installed Crystal compiler's macro interpreter
(`compiler/crystal/macros/`).

| Script | Use |
|---|---|
| `api_matrix.py [--all] [--class C] [--json OUT] [--check BASELINE]` | static diff of macro AST types, top-level builtins, and `(Class, method)` pairs against `compiler/crystal/macros/{types,methods}.cr`; `--check tools/macro_parity/baseline_1.22.json` exits 1 on regressions or newly added uncategorized Crystal methods |
| `method_fuzz.py [--only GROUP,...] [--random K] [--seed N]` | batched combinatorial differential fuzzer comparing pure macro methods against `crystal build --no-codegen` via `bin/probes/macro_eval_batch` (~1 s) |
| `ast_roundtrip.py [--only GROUP,...] [--harvest DIR --sample N]` | Tree-sitter CST ↔ Crystal AST shape, structural accessor, and Pass 2 re-emitted `{{ node }}` parse/AST round-trip oracle over `tools/fixtures/macro_ast/` and optional harvested real-world syntax, separating `#38` grammar errors from converter/emitter divergences |
| `macro_book_diff.py [--only TOPIC,...] [--mode both\|puts\|decls] [--flag FLAG]` | differential macro conformance suite over `tools/fixtures/macro_book/` comparing `{% puts %}` output and `DefMap` declarations against Crystal via `bin/probes/macro_book_probe` with inline `# cls:` / `# cls-decl:` deviations |

Run all four checks together with `make macro-parity`.


## Feature showcase (`tools/showcase/`)

Generates the PNG and animated GIF assets embedded in `docs/showcase.md` by
driving a real `clear-ls lsp` process (via `tools/lsp_client.py`) against
`tools/showcase/fixtures/` and rendering HTML cards with headless Chrome +
Pillow. Run `make showcase` (or `make showcase SHOWCASE_ONLY=hover-docs`).
See `tools/showcase/README.md` for how to add new scenarios.
