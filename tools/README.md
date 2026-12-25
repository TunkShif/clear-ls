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

## Crystal LSP suite (`tools/lsp_suite/`)

Multi-server Crystal LSP feature and semantics suite (issue #79, Python ≥ 3.14)
built on the generalized stdio client in `tools/lsp_client.py` and the real
installed Crystal stdlib + prelude. Built-in server profiles live in
`tools/lsp_suite/profiles/` for `clear-ls`, `marmennill`, `microlite`, and
`crystalline` (override binary paths with `CLEAR_LS_BIN`, `MARMENNILL_BIN`,
`MICROLITE_BIN`, `CRYSTALLINE_BIN`, or pass a custom `.toml`/`.json` profile
path).

```sh
make lsp-check                                                     # 17 stdio suites on bin/clear-ls
python3 tools/lsp_suite/cli.py --server clear-ls,marmennill,microlite,crystalline --tag portable
python3 tools/lsp_suite/cli.py --server clear-ls --track all       # stdio + headless Neovim track
python3 tools/lsp_suite/cli.py --server clear-ls --json out.json --markdown out.md
python3 tools/lsp_suite/cli.py --compare before.json after.json
python3 -m unittest discover -s tools/lsp_suite/tests -v
```

Assertions are tiered: Stage 0 (`UNSUPPORTED` / `ERROR` / `PROTOCOL_FAIL`),
Stage 1 (deterministic matchers + Crystal type normalizer), and Stage 2
(`UNSURE` queue with full source/response context for ambiguous formatting;
pass `--strict` to fail on `UNSURE`).

Portable stdio suites (`--tag portable`, backed by `tools/fixtures/`): `smoke`,
`calls`, `chains`, `workspace`, `ffi`, `macros`, `constants`, `constructors`,
`macrocalls`, `defmacros`, `recovery`, `typeparams`, `metaclass`, `heredocs`.
`clear-ls`-specific lifecycle suites (`--tag clear-ls`): `cache` (2-pass warm
cache), `facts` (stdlib export), `factbodies` (compiler fact bodies).

## Headless Neovim real-editor E2E checks (`tools/nvim/`, `tools/fixtures/`)

`make nvim-check` builds the release binary and runs the 8 checks that exercise
genuine Neovim client APIs (`vim.lsp.completion`, `vim.snippet`,
`vim.lsp.util.apply_workspace_edit`, `vim.lsp.buf.*`, insert-mode autotrigger,
`LspProgress`, and `/var` → `/private/var` symlink URIs). Run a single one with
`tools/nvim/run.sh NAME` or `make nvim-check NVIM_CHECKS=NAME`. Each check
copies `tools/fixtures/NAME/` to a temp dir, runs `nvim --clean --headless -n`,
asserts its expectations (non-zero exit on failure), and optionally writes JSON
to `NVIM_REPORT_JSON` and accepts `LSP_CMD_JSON` / `LSP_SERVER_NAME`.

| Check | Fixture | Verifies |
|---|---|---|
| `editing` | `editing/` | `vim.lsp.completion` conversion & `vim.snippet.expand` (accessor, setter, operator, `puts`, `map`, `with ... yield`), `apply_workspace_edit` for rename and refactor code action, alias inlay hints |
| `snippets` | `snippets/` | Neovim snippet expansion for `do ... end`, exhaustive `case`, definition snippets, and `require` path completion |
| `navigation` | `navigation/src/demo.cr` | `vim.lsp.buf.type_definition`, `vim.lsp.buf.declaration`, and `vim.lsp.buf.format({range})` + whole-document format |
| `annotations` | `annotations/src/demo.cr` | `[` trigger character, insert-mode `@[` and `@[JSON::` autotrigger (`xs = [` opens nothing), explicit annotation arg completions and hovers |
| `multiroot` | `multiroot/` | `vim.lsp.buf.add_workspace_folder` / `remove_workspace_folder` across two projects with independent `lib/dep`, diagnostics, and `workspace/symbol` |
| `progress` | `progress/` | Real `LspProgress` autocmd receiving `begin` → `end` for workspace indexing, compiler checks, and warm-up |
| `compiler` | `compiler/` | Async `vim.diagnostic.get`, `vim.lsp.inlay_hint` refresh after check, `:e` reload, fix+save clear, `clearLs/expandMacro`, and `apply_text_edits` formatting |
| `entries` | `entries/` | Convention entry resolution (`lib_ok`) and `window/showMessage` warning on adding `no_entry` workspace folder |

Shared helpers (`start`, `req`, `hover`, `set_line`, `check`, `check_eq`,
`check_contains`, `finish`) are in `tools/nvim/common.lua`. Every tool runs
unchanged on Linux and macOS: platform differences are handled inside them
(RSS vs footprint, `timeout`/`gtimeout`/perl, `ldd`/`otool`). On macOS the
fixture copies live under the `/var` → `/private/var` symlink on purpose (the
server must match a folder to buffers Neovim names by real path).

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
