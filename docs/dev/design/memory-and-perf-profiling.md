# Memory and performance profiling design

Design for probing, attributing, and benchmarking memory use and request
latency in `clear-ls`. Inspired by the static audit in
[issue #41](https://github.com/TunkShif/clear-ls/issues/41) (`main` @
`9fd9594`), with one goal: measure real live sessions before changing
data structures or eviction rules.

## Problem statement

A real Neovim session on `clear-ls` itself can push the server process to
~800 MB, while `tools/soak.py` stays under its 400 MB budget on Marten.

Three gaps cause this mismatch:

1. **Background warm-up is off in `tools/lsp_client.py` and on in editors.**
   `src/main.cr` sets `warmup_allowed = true`, while `tools/lsp_client.py`
   disables `warmup.enabled` by default. After 300 ms idle,
   `src/clear_ls/lsp/warmup.cr` walks every non-library `.cr` file in the
   index (`src/`, `spec/`, `tools/probes/*.cr`, etc.), calls `@vfs.load`
   (keeping each file parsed in `VFS#@disk` and `@files`), and calls
   `typing(state)` → `index.def_map_for(state.id)`.
   - **Hypothesis to verify:** on `clear-ls` itself, `warmup` may build
     separate `DefMap` and `IDE::Typing` instances for standalone files
     outside the project and spec views (`tools/probes/*.cr`, etc.) and
     load every workspace file into `VFS`.
2. **Existing benchmarks miss the memory-growth operations.**
   `tools/soak.py` never calls `textDocument/inlayHint` or
   `textDocument/semanticTokens/full`, never sends repeated `didChange`
   edits (which bump revisions and keep stale `Types::Infer` entries in
   `IDE::Typing#@results`), and never sends `didClose` (which runs
   `VFS#close` → `read_disk`). `tools/sweep.py` and `tools/lsp_bench.py`
   do not record memory.
3. **Raw RSS / physical footprint hides four different memory buckets.**
   `clear-ls` builds with `-Dcrystal_tree_sitter_no_init`, so Tree-sitter
   uses libc `malloc` while Crystal uses Boehm GC. Native `TSTree*`
   memory is freed only when Boehm GC finalizes `Syntax::Tree`, and freed
   libc blocks stay in arenas until `ClearLS::Memory.trim` (a no-op on
   macOS). One RSS number mixes:
   - live Crystal objects kept by caches and views,
   - Boehm GC free headroom and uncollected garbage,
   - live or unfinalized native `TSTree*` allocations, and
   - freed libc arena pages not returned to the OS.

## Architecture: four profiling layers

### Layer 1: In-process attribution (`clearLs/memoryStats`)

A read-only custom LSP request on `LSP::Server`, matching
`clearLs/syntaxTree`, `clearLs/expandMacro`, and `clearLs/clearCache`.
Both benchmark harnesses and a live Neovim session can query the same
running server process.

**Request:** `clearLs/memoryStats`
Optional params:

```json
{
  "gc": false,
  "trim": false
}
```

When `gc` is `true`, the handler captures OS/GC/libc/tree stats before
and after `GC.collect`. When `trim` is `true`, it also runs
`ClearLS::Memory.trim` and captures stats after the trim. By default,
the request does not mutate GC or allocator state.

**Response schema:**

- `os`:
  - Linux: `rss_bytes`, `rss_anon_bytes`, `pss_bytes`,
    `private_dirty_bytes`, `vm_rss_bytes`, `vm_hwm_bytes`, `vm_size_bytes`
    (from `/proc/self/smaps_rollup` and `/proc/self/status`).
  - macOS: `phys_footprint_bytes`, `resident_size_bytes` (from
    `task_vm_info`).
- `gc`: from `GC.prof_stats`: `heap_size`, `free_bytes`,
  `unmapped_bytes`, `live_bytes` (`heap_size - free_bytes - unmapped_bytes`),
  `bytes_since_gc`, `obtained_from_os_bytes`, `gc_no`,
  `reclaimed_bytes_before_gc`.
- `libc`:
  - Linux glibc: `LibC.mallinfo2` (`arena`, `uordblks`, `fordblks`,
    `hblkhd`).
  - macOS: `malloc_zone_statistics` (`blocks_in_use`, `size_in_use`,
    `size_allocated`).
- `trees_live`: atomic counter of allocated minus finalized
  `Syntax::Tree` instances. Comparing `trees_live` with the trees held by
  `VFS`, `IDE::Typing#@trees`, and `ExpansionStore#@trees` identifies
  leaked or unfinalized native trees.
- `vfs`: `interned_uris`, `files_total`, `open_overlays`, `disk_loaded`,
  `disk_cache`, `line_indexes`, `text_bytes`.
- `body_cache`: `files`, `bodies`, `exprs`, `bindings`.
- `indexes`: per root: `root`, `entries`, `words_files`, `words_total`,
  `rebuilds`, `view_stats`, `expansion_cache` (`entries`, `total_bytes`,
  `hits`, `misses`, `persistent_hits`), `built_def_maps` (per view:
  `kind`, `files`, `types`, `member_sites`, `attached_facts`,
  `reflected_def_bodies`, `constant_values`, `ancestors_cache`,
  `expansions`, `expansion_cached_trees`, `expansion_text_bytes`),
  `store_cache` (`packs_count`, `packs_bytes`, `expansion_packs_count`,
  `expansion_packs_entries`, `expansion_packs_bytes`), and `local_cache`
  (`items_pack_bytes`, `dirs_pack_bytes`, `fresh_entries`, `listed_dirs`).
- `typings`: count plus per live `IDE::Typing`: `results_total`,
  `results_stale` (entries whose revision no longer matches `VFS`),
  `call_facts_files`, `call_facts_bodies`, `call_facts_calls`, `trees`,
  `fact_nodes`, `texts_count`, `texts_bytes`, `expansions`,
  `summaries_cached`, `summaries_computed`, `summaries_hits`,
  `summaries_uncached`, `type_table_size`.
- `warmup`: `done`, `bodies`.
- `jobs_active`: active async job count.
- `stages` (present only when `gc` or `trim` is `true`): `before`,
  `after_gc`, `after_trim` snapshots of `os`, `gc`, `libc`, `trees_live`.

### Layer 2: Interactive session benchmark (`tools/session_bench.py`)

A deterministic stdio LSP client built on `tools/lsp_client.py`. It
models a real editor session, writes a structured JSON snapshot per run,
and can compare two JSON runs (`--compare BEFORE AFTER`).

**Parameters:**
- `--root PATH` (default: repository root)
- `--warmup on|off`
- `--cache cold|warm|off`
- `--edits N` (incremental body-only edits)
- `--churn N` (open/close file pairs)
- `--json PATH` (save snapshot)
- `--compare BEFORE AFTER` (print phase-by-phase memory and latency diffs)

**Phases:**
1. `init_index`: start server, open entry file, wait for `documentSymbol`.
2. `warmup_idle`: when `warmup=on`, poll `clearLs/memoryStats` until
   `warmup.done == true` (bounded timeout).
3. `multi_view_browse`: open files across `src/`, `spec/`, `tools/`
   (or non-project roots) and follow `textDocument/definition` into
   stdlib files.
4. `full_file_features`: run `textDocument/semanticTokens/full` and
   `textDocument/inlayHint` on each open file.
5. `edit_loop`: apply `N` body-only `didChange` edits (including
   multi-edit batches), running `inlayHint`, `hover`, and `completion`
   between edits.
6. `open_close_churn`: open and `didClose` `N` files with a hover or
   `inlayHint` on each.
7. `references`: run cold and warm `textDocument/references`.
8. `post_gc_trim`: query `clearLs/memoryStats` with `{"gc": true, "trim": true}`.

### Layer 3: Isolated component byte-cost probe (`tools/probes/mem_profile.cr`)

A Crystal library probe (built via `make probes`, like
`tools/probes/startup.cr`). It runs `GC.collect` + `ClearLS::Memory.trim`
between isolated steps and prints exact `Δ live_gc`, `Δ libc uordblks`,
and `Δ RSS` for:

1. `Cache::Store` + `Cache::Local` pack loading,
2. `Index#load` (`ItemTree`s and word sets),
3. building each view's `DefMap` (`project`, `spec`, `file`, `library`),
4. `IDE::Typing` inference over `N` bodies (comparing live heap before
   and after dropping transient solver fields vs. full `Infer`),
5. `VFS#load` over `N` files.

### Layer 4: OS / runtime profiling and CPU latency breakdown

- **Boehm GC flags (no code edits):** `GC_PRINT_STATS=1` and
  `GC_FREE_SPACE_DIVISOR` A/B runs on `session_bench.py`.
- **OS memory maps:** `/proc/<pid>/smaps_rollup`, `pmap -X`, and
  `/usr/bin/time -v` on Linux; `footprint -p <pid> --swapped`,
  `vmmap --summary <pid>`, and `MallocStackLogging=1` on macOS.
- **Opt-in latency breakdown:**
  - `CLEAR_LS_SLOW_MS` / `clearLs/perfStats` tracking per-method request
    counts, total/max/p99 durations, and `Types::Infer`
    `@@capturing_names` cache rebuild count.
  - `tools/sweep.py` extended with `--json` output and optional
    `--include-full` (`inlayHint`, `semanticTokens/full`).

## Build order

1. **Step 1:** `Memory` OS/GC/libc stats, `Syntax::Tree.live_count`,
   subsystem `memory_stats` accessors, `clearLs/memoryStats` handler, and
   unit specs.
2. **Step 2:** `tools/session_bench.py` with JSON export and `--compare`,
   then run baseline measurements on `clear-ls` (`warmup=on` vs. `off`).
3. **Step 3:** `tools/probes/mem_profile.cr` for per-component byte costs.
4. **Step 4:** Opt-in latency counters (`clearLs/perfStats`,
   `CLEAR_LS_SLOW_MS`, `@@capturing_names` rebuild counter) and
   `tools/sweep.py` JSON mode.

## Initial baseline measurements (2026-12-15, Linux x86_64, Crystal 1.22.3)

Measured locally on `clear-ls` (`dev/next` @ `f53544e` + profiling tools),
release build (`-Dcrystal_tree_sitter_no_init`).

### Session benchmark (`tools/session_bench.py`, 30 edits, 30 open/close churn)

| mode | peak OS RSS | post-GC+trim RSS | GC live | libc used | libc free (unreclaimed) | `trees_live` | built views | `typings` | `results (stale)` |
|---|---:|---:|---:|---:|---:|---:|---|---:|---|
| `warmup=off` | 559.0 MB | 472.9 MB | 305.7 MB | 89.5 MB | 128.7 MB | 1342 | `project: 1, file: 5, spec: 3` (9) | 9 | `1128 (491)` |
| `warmup=on` | 897.7 MB | 812.6 MB | 518.2 MB | 137.3 MB | 90.4 MB | 2750 | `project: 1, file: 40, spec: 3` (44) | 44 | `1128 (491)` |

Key findings from the live attribution:

1. **Background warm-up reproduces the ~800 MB case on its own.**
   `warmup_idle` grew RSS from `98.4 MB` to `560.8 MB` (+462.4 MB) by
   building 44 views (`40` standalone `file` views from `tools/probes/`
   etc.) and 44 `IDE::Typing` instances, and loading 227 files into
   `VFS#@disk`.
2. **`IDE::Typing#@trees` holds ~80% of all live native `TSTree*`s.**
   After `GC.collect`:
   - `warmup=on`: `2193` of `2750` live trees are in `Typing#@trees`
     (44 typings × up to 256), `229` in `VFS`, `142` in `ExpansionStore`.
   - `warmup=off`: `1071` of `1342` live trees are in `Typing#@trees`
     (9 typings), `111` in `VFS`, `42` in `ExpansionStore`.
   These pinned trees also keep `90–129 MB` of freed glibc arena memory
   (`fordblks`) from returning to the OS even after `malloc_trim(0)`.
3. **Each parsed `.cr` file expands ~33× in native Tree-sitter RAM.**
   In `bin/probes/mem_profile`: `vfs_load(50f)` read `1.21 MB` of source
   text and allocated `+40.6 MB` of native libc `uordblks` (~0.81 MB per
   file) with only `+1.5 MB` GC live.
4. **Retained `Types::Infer` instances are ~120 KB GC live each.**
   In `bin/probes/mem_profile`: `typing+infer(10f)` (803 bodies) added
   `+93.8 MB` GC live (`+126.3 MB` OS RSS). During 30 body-only edits,
   `results_stale` grew from `0` to `349`.
5. **Persistent cache pack buffers are minor in comparison.**
   `pack_buf` was `5.9–7.1 MB` (`+13.6 MB` GC live in `mem_profile`),
   less than 2% of the `812.6 MB` session total.

## Optimization results (2026-12-15, local `dev/next`)

Five incremental local commits were applied and measured with
`tools/session_bench.py` (30 edits, 30 churn, warm cache, release build
`-Dcrystal_tree_sitter_no_init`) on Linux x86_64:

1. `94c0c5a` — Scope warm-up to project + grouped spec views, read closed
   files transiently during warm-up, and add LRU caps to `VFS#@disk`
   (`32`), `VFS#@line_indexes` (`256`), and `IDE::BodyCache` (`64`).
2. `b7a972e` — Compact cached `Types::Infer` instances (`Infer#compact!`
   drops CFG/dataflow/worklists/parser/tree while preserving query answers
   and return type), bound `IDE::Typing#@results` (`256` LRU), and evict
   stale revisions on `didChange` / `didClose`.
3. `3dbff26` — Share one bounded `IDE::Typing::SourceCache` (`256` def
   trees, `8` full trees, `128` texts) across all `IDE::Typing` views.
4. `db95a74` — Reuse complete warmed `CallFact`s in `IDE::References`
   without loading closed files into `VFS`/`BodyCache`, move
   `capturing_names` cache onto `Semantics::DefMap` (eliminating cross-view
   thrashing), avoid re-parsing/pinning on `didClose`, and LRU-evict idle
   (no open buffer) non-project `Workspace::Index::View`s (`4`).
5. `00126b1` — Deterministically dispose strictly-owned transient
   `Syntax::Tree` and `Syntax::Parser` instances (`Parser#reparse`,
   `Workspace::Index` workers, `warmup`, `did_close`, `DefMapBuilder#build`,
   `Items::Lower`, `Completion`, `StatementSite`, `SignatureHelp`).

### Before vs. after (`tools/session_bench.py`, `clear-ls`)

| mode | metric | baseline (`c6ddf8d`) | after (`00126b1`) | delta |
|---|---|---:|---:|---:|
| `warmup=on` | peak OS RSS | 897.7 MB | 363.0 MB | -534.7 MB (-59.6%) |
| `warmup=on` | post-GC+trim RSS | 812.6 MB | 349.1 MB | -463.5 MB (-57.0%) |
| `warmup=on` | `warmup_idle` RSS | 560.8 MB | 198.5 MB | -362.3 MB (-64.6%) |
| `warmup=on` | `edit_loop` RSS | 860.1 MB | 352.9 MB | -507.2 MB (-59.0%) |
| `warmup=on` | final GC live | 518.2 MB | 220.9 MB | -297.3 MB (-57.4%) |
| `warmup=on` | final libc used | 137.3 MB | 33.3 MB | -104.0 MB (-75.7%) |
| `warmup=on` | final `trees_live` | 2750 | 347 | -2403 (-87.4%) |
| `warmup=on` | built views | 44 | 9 | -35 |
| `warmup=on` | `results (stale)` | 1128 (491) | 317 (0) | -811 (-491 stale) |
| `warmup=on` | `inlayHint` p95 | 85.2 ms | 57.2 ms | -28.0 ms (-32.9%) |
| `warmup=on` | `capturing_names_rebuilds` | 28 | 9 | -19 |
| `warmup=off` | peak OS RSS | 559.0 MB | 341.0 MB | -218.0 MB (-39.0%) |
| `warmup=off` | post-GC+trim RSS | 472.9 MB | 309.3 MB | -163.6 MB (-34.6%) |
| `warmup=off` | `edit_loop` RSS | 551.0 MB | 284.0 MB | -267.0 MB (-48.5%) |
| `warmup=off` | final GC live | 305.7 MB | 183.2 MB | -122.5 MB (-40.1%) |
| `warmup=off` | final libc used | 89.5 MB | 59.1 MB | -30.4 MB (-34.0%) |
| `warmup=off` | final `trees_live` | 1342 | 383 | -959 (-71.5%) |

### Remaining high-leverage opportunities (not yet implemented)

1. **Shared immutable stdlib/prelude `DefMap` base across views:** Each
   built view (`project`, `spec`, `file`) still duplicates all ~480 prelude
   files (~1,112 types, ~24,174 member sites, ~341 macro expansions),
   costing ~10–15 MB GC live per simultaneously-open view.
2. **Boehm GC heap return (`GC_FREE_SPACE_DIVISOR` / periodic trim):**
   In `warmup=on`, `GC_heap` remains `279.8 MB` with `58.9 MB` free after
   GC, and `libc_free` stays `82.6 MB` (partially unmapped via
   `malloc_trim`).
3. **Large-repo (`Marten`, `Crystal` compiler) verification:** The numbers
   above were measured on `clear-ls` itself; larger repos with heavier
   macro expansion and spec suites remain unbenchmarked on this branch.

