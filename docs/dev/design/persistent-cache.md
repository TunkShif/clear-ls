# Persistent index cache (Phase 11)

Design for the cache that lets clear-ls skip parsing and lowering on
start. Measured before writing it (October 2026, release build, Crystal
1.22.0); the plan and its outcome are in the
[roadmap](../../archive/roadmap.md#phase-11--startup-and-warm-caches).

**As built** (differences from the design below):

- Local entries are validated by size + mtime (ns) only, so a hit
  doesn't read the file; global entries by size + content hash.
- Resolved requires are not stored: they are resolved on every load
  (~7 ms on Marten across workers), which keeps glob requires and new
  files correct without invalidating dependents.
- The build key is `VERSION` + `BUILD_ID` (`tools/build/build_id.sh`: digest of
  every file under `src/`, committed or not, and the grammar commit) +
  `SCHEMA` (`8`) in the header; the grammar ABI is implied by the grammar commit.
- Local packs are keyed by Crystal version, target and `CRYSTAL_PATH`.
- Commands: `clear-ls cache info|clear [ROOT]`; no `--no-cache` for the
  other CLI commands (they don't use the cache).
- Packs aren't decoded lazily per file in practice: every indexed file is
  decoded at start (23–27 ms for Marten's 5.9 MB).
- `SCHEMA = 8` adds `PackKind::Expansions` sibling packs
  (`<pack>.expansions.pack`) in the global layer for eligible depth-0
  declaration macro expansions in stdlib and shard packs (below).

## Measurements

Marten (`tools/bench/external.sh`), 1955 indexed files; today `Index#load`
takes ~1.1 s on 8 workers.

| layer | files | source | encoded item trees | gzip | parse+lower (1 thread) | read+hash |
|---|---|---|---|---|---|---|
| stdlib (prelude closure) | 460 | 4.8 MB | 3.6 MB | 1.0 MB | 1.5 s | 6 ms |
| shards (`lib/`) | 149 | 0.8 MB | 0.85 MB | 0.19 MB | 0.24 s | 2 ms |
| project | 1346 | 4.8 MB | 1.5 MB | 0.3 MB | 1.4 s | 6–84 ms |

- Decoding all 1955 trees from one 6 MB binary file: 15–25 ms. Stat of
  every file: ~10 ms. `crystal env` + `crystal --version`: ~27 ms.
- Word sets: ~110k hashes for the Marten workspace (~0.9 MB as `u64`).
- This repo: 489 files, 3.6 MB encoded, load 0.73 s.

So a warm start fits well under the 300 ms target; the remaining cost
is DefMap building and require resolution, which step 1 measures.

## What a cached entry depends on

An `Items::ItemTree` depends only on the file's **text** and on the
clear-ls build (grammar, lowering code):

- `{% if flag?(...) %}` is kept as `Cond`s and evaluated later (require
  resolution, DefMap), so target flags don't enter the tree.
- Ranges are byte offsets, so the file's path doesn't enter it either.
- Requires are stored as written (`Require#path`); resolving them depends
  on `CRYSTAL_PATH`, flags and the requiring file's location, so the
  resolved list (`Index::Entry#requires`) belongs to the project.

That is why trees of the stdlib and of shards can be shared between
projects, while resolved requires and word sets cannot.

## Two layers

| | global | project-local |
|---|---|---|
| where | `$XDG_CACHE_HOME/clear-ls/` (else `~/.cache/clear-ls/`); macOS `~/Library/Caches/clear-ls/`; Windows `%LOCALAPPDATA%\clear-ls\`; override `CLEAR_LS_CACHE_DIR` / `initializationOptions.cache.dir` | `<root>/.clear-ls/cache/`, with `.clear-ls/.gitignore` containing `*` |
| contents | item trees of the stdlib and of each shard version; stdlib compiler facts; `<pack>.expansions.pack` sibling packs for depth-0 macro expansions | item trees of project files, path dependencies and extra `CRYSTAL_PATH` entries; resolved requires; word sets; the list of global packs used; residual compiler facts (below) |
| pack key | stdlib: `stdlib-<crystal version>-<hash of the stdlib's real path>`; shard: `shard-<name>-<version>` from `lib/.shards.info` | one manifest per project |

- **Entries are validated by content, not by key.** Every entry records
  size, mtime and a content hash. Shards are cloned per project (each
  `lib/` has its own mtimes) and people do patch files in `lib/`, so a
  global entry is used only if the size and content hash match. mtime is
  a shortcut: in the local layer same size and mtime → trust it without
  hashing; in the global layer an entry keeps the mtime of the checkout
  that wrote it, and that checkout's unchanged files are trusted
  without reading (Phase 15: ~600 reads per Marten warm start). Other
  checkouts and touched files are checked by content; entries aren't
  re-stamped (two checkouts would rewrite the pack on alternating
  starts).
- **Directory listings** (Phase 15): `<root>/.clear-ls/cache/dirs.pack`
  keeps the names of each walked directory by its mtime (which changes
  on add, remove or rename), so an unchanged directory isn't opened.
  Children are still `stat`-ed (kinds, nested `shard.yml`).
- **Path dependencies** (`path:` in `shard.yml`; `lib/<name>` is a
  symlink) change like project code: they go into the local layer.
- **The stdlib pack grows.** Projects require different parts of the
  stdlib (json, http, ...). A pack is extended with new entries when a
  project needs files it lacks (merge → new pack → rename). Indexing the
  whole stdlib (1646 files) once in the background is a later option.
- **Eviction.** Packs record their last use; `clearLs/clearCache` and
  start-up housekeeping drop packs that weren't used for 30 days, and
  stdlib packs of Crystal installations that no longer exist.

## Invalidation key

Every pack header holds a build key; a mismatch means the pack is
ignored and rewritten, never an error.

- `ClearLS::VERSION`: bumped as part of the workflow
  ([development.md](../development.md#versions)).
- `Cache::SCHEMA`: an integer bumped when the file format changes.
- `Syntax::Grammar.abi_version` and the tree-sitter-crystal commit.
- `src/` content digest (`tools/build/build_id.sh`): hashes every file under
  `src/` (committed or not), so docs/spec/tools commits preserve packs while
  any analyzer change invalidates and rewrites them cleanly.

Crystal upgrades need no key: they change the stdlib path and version,
so the pack name changes. Specs use a temp cache directory.

## Hashes must be stable

Crystal's `String#hash` is seeded randomly per process (two runs of
`p "hello".hash` print different values). `ItemTree#fingerprint`,
`Index.words` and `CompilerFacts#digests` all use it, so as written they
can't be stored. They move to a fixed 64-bit hash written in clear-ls,
such as FNV-1a or xxHash64. Not `Digest::CRC32` (adds libz) or
`Digest::SHA256` (adds OpenSSL): the binary links neither today.

## File format

Custom binary with `IO#write_bytes` (little-endian). JSON was rejected
because it is several times larger and slower to decode; MessagePack would
need a shard.

```text
header     magic "CLSC" | schema u32 (8) | build key str | kind u8
           (Stdlib / Shard / Local / Facts / Expansions) | pack key str
strings    string table: count, then length-prefixed UTF-8 (names, restrictions,
           docs and types repeat heavily; payloads refer to indices)
directory  per file: relative path, size u64, mtime i64, content hash u64,
           payload offset u32, length u32
payloads   per file: ItemTree — items (kind, visibility, origin, name, ranges,
           doc, detail, initializer flag, annotations, Cond tree, header, signature, includes,
           extends, children, MacroCall/InlineMacro, order), requires as written (+ conditions),
           mixins, recovered flag; local layer adds resolved requires and the word set
trailer    checksum u64 of everything above
```

- The directory allows decoding files lazily, one at a time.
- Packs are never modified in place. A writer writes `<name>.tmp.<pid>`
  and renames it over the pack, so readers (another editor, another
  clear-ls) always see a whole file. A bad checksum or a short read
  means the pack is treated as missing.
- The codec is written by hand for every record. A round-trip spec
  (encode, then decode the stdlib and a fixture project, and compare
  fingerprints and `dump-items` output) catches a field added to `Item`
  but not to the codec.

## Persistent expansion packs (`PackKind::Expansions`, `SCHEMA = 8`)

`Workspace::Index#expansion_cache` (`Semantics::ExpansionCache`, LRU, 16,384
entries / 64 MiB) caches depth-0 declaration macro calls, inline macros, and
argument-free hooks in memory across `DefMap` rebuilds, validated by
`(macro_fingerprint, call_text_hash, HostRead log)`.

To share stdlib and shard expansion work across restarts and projects,
`Cache::Store` persists eligible entries in sibling packs
`<pack>.expansions.pack` (`PackKind::Expansions`, `SCHEMA = 8`) alongside
each stdlib or shard item pack in `packs/`.

- **Eligibility:** only depth-0 successful expansions whose `HostRead` log is
  empty or contains only `FlagRead` / `VersionRead` are persisted. Entries
  with `PathRead` or `TypeMetaRead`, generated macros, or any non-virtual
  path outside the pack root are excluded.
- **Process-independent keys and spans:** keys (`PersistedExpansionKey`) use
  pack-relative paths (`macro_path`, `macro_range`, `macro_fingerprint`,
  `call_path`, `call_range`, `call_text_hash`, `scope_full_name`,
  `owner_kind`) — never `FileId`s, `TypeId`s, or `ExpansionStore` IDs.
- **Payload:** each `PersistedExpansionEntry` stores `text`, a path-based
  `PersistedSpanMap` (where `nil` path represents `VIRTUAL_FILE_ID`),
  `raw_fingerprint`, `skipped_file`, `reads` (`Flag` / `Version` only), and
  `raw_tree` (`Items::ItemTree?`).
- **Bounds and lifecycle:** capped per pack at `MAX_EXPANSION_ENTRIES = 4096`,
  `MAX_EXPANSION_BYTES = 16 MiB`, and `MAX_EXPANSION_VARIANTS = 4` per key.
  Packs are loaded lazily on session cache miss, hydrated into the session
  LRU, written atomically on flush, touched for 30-day eviction, and
  reported in the `index ready` log line.

## Compiler facts

Declaration macros, inline declaration macros, and hooks now expand directly
in `DefMapBuilder` (with stdlib and shard depth-0 expansions cached in
`<pack>.expansions.pack`). Compiler facts serve strictly as the residual
layer behind owned expansion: undeclared instance variable types (`@x = expr`,
`out @x`, type-body `@x = v`, reopened stdlib types), macro-generated def
bodies that still contain type-dependent macro syntax (`@def`,
`@type.instance_vars`, `typeof`, e.g. `JSON::Serializable`), external/`run`/
ECR or fail-closed declaration macros, unemitted overloads, and stdlib gap
methods.

Facts are what the exporter prints after a `crystal build --no-codegen`
of an entry point, for types with code under the project root (which
includes `lib/` shards but not the stdlib). Project method facts are
pre-filtered by `CompilerFacts.filter_source_defs` to drop obvious
unconditional `Origin::Source` defs outside `MacroCall`/`InlineMacro`
ranges, and merged/prepared on `Fiber::ExecutionContext::Isolated`.

**Facts are a property of the whole program, not of a library.** An
experiment with a shard `libx` in `lib/` and a project using it (the
exporter source from `Exporter.source`, `crystal build --no-codegen`,
Crystal 1.22) showed:

- `macro included` in the shard, with `include Libx` in project class
  `Foo`, gives the fact `Foo#generated_foo`, located in the project
  file.
- `macro finished` with `@type.all_subclasses` in shard class
  `Libx::Base`, after the project adds `class Widget < Libx::Base`,
  gives `Libx::Base.make_widget`. The location is in the **shard's**
  file, but it exists only because of the project.
- When the project reopens a shard class (`class Libx::Counter; def
  reset; ...`), new members and ivar assignments are added to the
  shard's type, and its ivar types are unions over every assignment in
  the program.
- Ivar types did not depend on call sites: an unrestricted `@x` that
  can only be typed from calls is a compile error asking for an
  annotation. Calls with different argument types didn't change facts.
- Target flags, `-D` defines, `compare_versions(Crystal::VERSION, ...)`
  and which files are required at all (a shard file outside the closure
  has no facts) all change the output.

So per-check facts are **never stored in the global layer**. They are stored in the
project-local layer as the merged snapshot per entry point
(`Diagnostics#@entry_facts`), keyed by entry, Crystal version, flags and
build key, together with the per-file digests they already carry
(switched to the stable hash).

On a warm start the snapshot is applied immediately, under the existing
rule: facts of a file whose saved text no longer matches its digest are
skipped. The first check replaces the snapshot. This covers edits to the
file that contains the fact's location. It does **not** cover a fact
caused by another file, like `make_widget` after `Widget` was deleted
while the server was not running: such a fact stays until the first
check finishes. That is acceptable for best-effort semantics, and still
better than missing residual facts until the first check (undeclared ivar
types and `JSON::Serializable` def bodies come from facts).

### The stdlib facts pack (Phase 20)

The exception: a program that requires every top-level stdlib file and
nothing else (`Exporter.stdlib_program`) has no project code, so its
facts are the same for every project on one Crystal version and target.
`Compiler::StdlibExport` compiles it once (temp directory,
`CRYSTAL_PATH` = the stdlib; the prelude alone if that fails), keeps
only the facts that source items don't give (`CompilerFacts.gaps`), and
`Store#write_stdlib_facts` writes them to
`packs/stdlib-facts-<stdlib key>-<target>.pack` (kind `Facts`, one
payload `stdlib`, same encoding as `facts.pack` entries:
`Cache.write_facts`). Key: the stdlib pack key (Crystal version, stdlib
path digest) plus the target; the build key is checked as for every
pack. Checks pass no `-D` flags, so none are in the key. Reads touch the
pack, so eviction treats it like the stdlib pack; `clearLs/clearCache`
deletes it and writes this session's facts back.

Measured (Linux, Crystal 1.22.2): 1.8 s compile, 327 MB peak in
`crystal`; 4,113 methods and 2,753 ivars after the filter; 223 KiB.

## Commands and options

- `clear-ls lsp --no-cache` and `initializationOptions.cache.enabled =
  false`: neither read nor write.
- `clearLs/clearCache` (`workspace/executeCommand`): drops the project's
  local layer and the global packs it uses, then re-indexes.
- `clear-ls cache info` / `cache clear` CLI for inspection.

## Open questions

- DefMap building and require resolution on a warm start are not
  measured yet. If they dominate, a later step can cache resolved
  views, but that needs invalidation over the whole require closure.
- Whether to index the full stdlib in the background so every project
  shares one complete stdlib pack.
