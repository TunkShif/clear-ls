# clear-ls architecture

How the code is organised and why. Phase plans and status live in
[roadmap.md](../archive/roadmap.md); pitfalls in [gotchas.md](gotchas.md); known
differences from the language reference in [book-gaps.md](book-gaps.md). The design
background is in [design/](design/) (written for the earlier "Opal"
prototype; names differ, architecture applies).

## Layers

`src/clear_ls/`, dependencies point downward (a layer only uses the ones
above it in this table):

| Layer | Files | Role |
|---|---|---|
| base | `base/text_range.cr`, `line_index.cr`, `stable_hash.cr`, `memory.cr`, `cooperative.cr` | `TextRange`, `FileId`; byte ↔ point ↔ LSP position (utf-8/16/32), invalid UTF-8 safe; XXH64 for persisted hashes; `malloc_trim`; cooperative slice abort checkpoints |
| syntax | `syntax/grammar.cr`, `kinds.cr` (generated), `node.cr`, `tree.cr` | static grammar FFI, `Kind`/`Field` enums by symbol id, `Node` wrapper, incremental `reparse`, `parse_ranges` (included ranges), plain `{% if %}` branches as code (`macro_branch`, `node_at`, `walk_code`) |
| macros | `macros/value.cr`, `convert.cr`, `interpreter.cr`, `methods.cr`, `span_map.cr` | macro evaluator: CST → `Value` (incl. `TypeNodeV` over a host `TypeRef`), arg binding, `{% if/for/begin/verbatim %}`, `%var` fresh names, escapes, fail-closed method dispatch (`Expander` over a `Host`), `SpanMap` (`Exact`/`CallSite`/`MacroDef`) |
| vfs | `vfs.cr` | `FileId` interning, overlays over disk, immutable `Snapshot`, `FileState` (revision, tree), bounded disk-state & line-index LRUs with stable `@disk_revisions` |
| items | `items/item.cr`, `cond.cr`, `lower.cr`, `dump.cr` | CST → per-file `ItemTree` (declarations, `MacroCall`, `InlineMacro`, statement `order`); `{% if flag? %}` via reparsed ranges + `Cond`; ERROR & unclosed-def spill recovery (`spill_boundary`); selective built-in accessors/record/`forward_missing_to`; `fingerprint` / `structural_fingerprint` |
| cache | `cache/pack.cr`, `store.cr`, `local.cr`, `facts.cr` | binary packs (`SCHEMA = 8`: string table, checksum, atomic write); global stdlib/shard item packs, stdlib facts pack, and `PackKind::Expansions` sibling packs; project-local packs with word sets and residual compiler facts |
| semantics | `semantics/def_map.cr`, `def_map_builder.cr`, `decl_host.cr`, `decl_type_expr.cr`, `expansion_store.cr`, `build_stats.cr`, `def_id.cr` | program-order `DefMapBuilder` (declaration macro & hook expansion via `DeclHost`/`DeclTypeRef`/`UnionTypeRef` + `DeclTypeExpr` + `HostRead` log); `ExpansionStore` (lazy CST LRU, max 256) & `ExpansionCache` (65,536 entries / 64 MiB); `BuildStats` (stored expansions, bytes, failures, cap flags) on `DefMap#stats`; merged types, `lookup_path`, ancestors, `namespace_at` (`mapped_namespaces`, explicit-receiver `def` scopes), `owner_of`, `attached_facts`, `add_synthetic` |
| workspace | `workspace/project.cr`, `require_resolver.cr`, `index.cr`, `compiler_facts.cr` | `crystal env` detection, `CrystalPath`-compatible requires, parallel indexing, session `ExpansionCache`, incremental early cutoff for DSL macro blocks (reads-covered), one DefMap per program view (`Index::View`), residual `CompilerFacts` (`filter_source_defs`, ivar dedup) |
| hir | `hir/expr.cr`, `body.cr`, `lower_body.cr`, `dump.cr` | def/file body → arena HIR with scopes, bindings, read/write refs; `{% if %}` chains as `MacroIf` with a `Cond` per branch |
| flow | `flow/builder.cr`, `cfg.cr` | HIR → CFG of evaluation-ordered ops, branches, merges, rescue edges |
| types | `types/ty.cr`, `type_expr.cr`, `infer.cr`, `call_resolver.cr`, `summaries.cr` | interned `Ty`, restriction parser, `Subst`, dataflow `Infer`, overload resolution, per-call-shape return summaries |
| compiler | `compiler/job.cr`, `output.cr`, `toolchain.cr`, `checker.cr`, `exporter.cr` | `crystal` subprocesses and their output (no LSP types) |
| ide | `ide/*.cr` | protocol-free features: analysis, locals, typing, completion, type info, tokens, signature help, navigation, references/rename |
| lsp | `lsp/transport.cr`, `json_rpc.cr`, `server.cr`, `features.cr`, `settings.cr`, `diagnostics.cr`, `formatting.cr`, `expand.cr`, `code_actions.cr`, `job.cr`, `warmup.cr`, `memory_stats.cr`, `perf_stats.cr` | stdio server, one index per workspace root; `features.cr` and the others reopen `Server` |

`compiler/` sits beside `types/`: it does not depend on analysis, and
`workspace/compiler_facts.cr` turns its output into DefMap members.

CLI (`src/main.cr`): `lsp [--no-cache]`, `dump-cst [--ranges] FILE`,
`dump-items FILE`, `dump-hir FILE LINE`, `dump-cfg FILE LINE`,
`cache info|clear [ROOT]`, `version`. Requests beyond LSP:
`clearLs/syntaxTree`, `clearLs/expandMacro`, `clearLs/clearCache`,
`clearLs/memoryStats`, `clearLs/perfStats` (see README / [editors.md](../editors.md)).

## Pipeline

```text
VFS (disk + overlays) → snapshot → Tree-sitter CST
   ├── item lowering → ItemTree → DefMapBuilder (program-order macro expansion) → DefMap (+ residual compiler facts) / Index
   └── body lowering (on demand) → HIR → CFG → Infer → CallResolver
                                                ↑ Summaries (other defs' bodies) & lazy value-macro evaluation
crystal build/tool (background fibers) → diagnostics, residual compiler facts, expandMacro
```

## Design decisions

- **Tree-sitter only in `syntax/`.** Everything above uses `Kind`/`Field`
  enums or HIR. Kinds are generated (`make syntax-gen`, `tools/build/gen_syntax.cr`)
  from `vendor/tree-sitter-crystal/src/node-types.json`; reserved names get
  a `Node` suffix (`Kind::StringNode`, `Field::ClassNode`).
- **Two trees.** Declarations (`ItemTree`/`DefMap`) and bodies
  (`HIR::Body`, lowered on demand, cached per file revision in
  `IDE::BodyCache`).
- **Body-only edits do not rebuild the DefMap** (`ItemTree#fingerprint`;
  `Index#rebuilds` is asserted in specs). The DefMap shares the file's
  `Item`s, which take the new positions in place (`Item#move_to`), and
  recorded expansions shift their source spans (`DefMapBuilder.shift_expansions`).
  Edits inside DSL macro blocks also avoid a rebuild via
  `Index#try_early_cutoff`: when `structural_fingerprint` and requires match,
  only the changed `MacroCall` subtrees re-expand in place and update spans
  and offsets when each expansion's `ItemTree#fingerprint` is unchanged and
  its reflection reads are covered by the recorded ones
  (`DeclHost.reads_covered?`). Unchanged sibling nested subtrees (such as
  `add_route`/`enforce_route_uniqueness` or `ECR.def_to_s`) are shifted and
  reused without re-evaluating constant mutations. Adding, editing, or
  removing non-macro constant-receiver calls or plain `def`s also stays in
  place via `DefMapBuilder#prepare_non_macro_or_def_update`
  (`apply_tree_splice` / `apply_def_map_plan`) when fail-closed reflection,
  hook, and compiler-fact guards hold, invalidating affected callers by
  def and call-name reads (`Typing#invalidate_summaries`). In `Items::Lower`,
  `spill_boundary` / `spill_trigger?` and recursive `lower_nodes` recover
  downstream sibling declarations across unclosed `def`s without
  misattributing downstream `@ivar` writes (`assigned_ivars(..., limit:)`).
  When an incomplete `.` or `::` before a
  keyword (`end`, `if`, etc.) unbalances outer blocks,
  `Index#try_dangling_member_cutoff` retries with a byte-length-preserving
  sanitized copy so completion keystrokes keep downstream declarations intact.
- **A file sees what its program sees.** One DefMap per view: the
  project (prelude + closure of resolved entries: `compiler.entries`,
  `shard.yml` targets, or conventional `src/<name>.cr`; else `src/`), each nested
  project, each spec program, and each other workspace file (scripts,
  loose files: prelude + own closure). `Index#def_map_for(file)`; the
  server keys Typing by map and keeps it while the map is live.
- **Tree-sitter allocator is libc malloc** (`-Dcrystal_tree_sitter_no_init`
  in `CRYSTAL_FLAGS`): 17 MB vs 282 MB GC heap and 4.7× faster parallel
  parsing; re-measured in Phase 11 (Boehm 2.5× slower to index Marten,
  higher RSS after searches). Native strings from Tree-sitter are freed
  with `Syntax.free_native`.
- **Caches are an optimisation, never a source of truth.** A pack that
  fails to read, has another build key, or doesn't match a file's
  size/hash is ignored; the file is parsed. Persisted hashes use
  `StableHash`, never `#hash` (seeded per process).
- **Unknown stays unknown.** No name-based guessing; unions over 8 members
  widen to unknown; unknown arguments never eliminate an overload.
- **Completion analyses a patched copy** of the buffer with `__cl__` at the
  cursor (incomplete code parses badly otherwise). Inside a `def`,
  `Completion#patched_node` parses only the enclosing def range
  (`Parser#parse_ranges`), keeping file coordinates and falling back to a
  full parse at file or type level. Signature help patches in a placeholder
  plus `)`.
- **Typing state** (`IDE::Typing`: TypeTable + caches) is recreated when the
  DefMap object changes (`Server#typing`). `Typing#@results` stores compacted
  `Infer` results in a bounded LRU (evicting stale revisions), `Typing::SourceCache`
  bounds shared def-range parses and closed-file texts across views, idle
  non-project views LRU-evict, and transient `Syntax::Tree` / `Syntax::Parser`
  instances dispose deterministically (`#dispose`).
- **The compiler is authoritative but never blocks.** Diagnostics come only
  from `crystal build --no-codegen`; clear-ls publishes no approximate
  errors. Compiler work runs on fibers. Requests that need it either use
  cached results (facts) or are answered later (`LSP::Deferred`).
- **Compiler facts are strictly the residual/fallback layer.** Declaration
  macros, inline declaration macros, and hooks expand directly in
  `DefMapBuilder` first. `Workspace::CompilerFacts` fills only what owned
  expansion and source items lack: undeclared instance variable types
  (`@x = expr`, `out @x`, type-body `@x = v`, reopened stdlib types),
  macro-generated def bodies that still contain type-dependent macro syntax
  (`@def`, `@type.instance_vars`, `typeof`, e.g. `JSON::Serializable`,
  attached via `DefMap#attached_facts`), external/`run`/ECR/`{% raise %}` or
  budget-capped declaration macros that fail closed, unemitted overloads
  (`fact_key`, `fact_yields?` for `delegate`), and stdlib gap methods
  (`Int32#+`, `Enum#to_i8`, etc.). Added items are labelled
  `Origin::Compiler` and dropped for files saved since the check. Two
  sources: per-check project facts (pre-filtered by
  `CompilerFacts.filter_source_defs` to drop obvious unconditional
  `Origin::Source` defs outside `MacroCall`/`InlineMacro` ranges, merged and
  `prepare`d on `Fiber::ExecutionContext::Isolated`) and the **stdlib facts**
  (`Compiler::StdlibExport`: one stdlib-only program per Crystal version and
  target, run after the first check, filtered by `CompilerFacts.gaps`, kept
  in the global layer). The index applies stdlib facts first, and `apply`
  deduplicates identical stdlib and project compiler ivars. A fact at a `{%`
  matches items up to its `{% end %}`; overloads from one location stay
  apart (compiler sites never count as declared). When every candidate of a
  call is a fact, built-in rules type it first (`Infer#builtin_return`:
  `1 + x`, `Proc#call`). A method fact carries the body the compiler
  materialised (`m.body` inside `macro finished`), as an escaped literal on
  the `M` line; the body is nil when it is macro code (`{% %}`, `{{ }}`), a
  primitive stub, or empty. Inference reads fact bodies (and attached-fact
  bodies when a synthesized def still has unexpanded macro syntax) like a
  source def's body (`IDE::Typing#def_node`, `Infer#declared_return`,
  `yield_summary`). The stdlib export sends bodies only for headers without
  a return type: its annotations are already exact and the pack stays near
  280 KiB.
- **`forward_missing_to`** lowers to a `macro method_missing` item with
  the target in `detail`; `Infer#forwarded` resolves a call on the
  target when no overload of the receiver fits (`forward_target`:
  ivar or no-argument method, generic bindings, 3 levels). Enum member
  predicates are items too (`Lower#enum_predicates`).

## Internals by area

### Flow and inference

`HIR::LowerBody` gives fixed child shapes: `If` = [cond, then, else] with
`Nop`; `Case` = [subject|Nop, When..., else]; tagged `Rescue` clauses.
`HIR::Body` also caches lazy O(1) lookup indexes (`find_expr`, `block_args`,
`type_decl_expr`, `first_assign_expr`, `assign_target?`).
`Flow::Builder` → `CFG` with `Eval`/`Enter` ops, `Branch` tests (`Truthy`,
`CaseWhen`), `merges` (value sources of join expressions), rescue
`handler`/`exc_preds`, and a dead-code `fallback`. `Types::Infer#run` =
`solve` (worklist, reverse postorder, widening after 8 changes) +
`solve_dead`; `eval_expr` is the per-op transfer; `refine` applies
`narrowing`/`case_facts` per edge; `env_before`/`env_at` replay a block to
a program point (completion via `Typing#infer_at_live`). Cached bodies in
`IDE::Typing#@results` are extracted via `Infer#to_result` into immutable
`Types::InferResult` values so transient solver state, CFG, CST/source
references, and closures are immediately eligible for GC.

### Call resolution

`Types::CallResolver`: `bind` (structural: positional, named, defaults,
splats, block), `compat`/`matches` (three-valued; `autocast?` has the
number autocasting rules, and `rank` tries an exact pass before a casting
one),
`rank` (union arguments expanded into ≤16 runtime combinations;
`shadows?` drops a candidate only when a definitely matching one is at
least as specific). `Infer#resolve_call`/`method_groups`/`resolutions`;
`Infer#primitive_op` covers number methods that the stdlib generates with `{% for %}`.
IDE: `CallContext` (textual enclosing-call scan), `SignatureHelp`,
`Navigation` (implementation, outgoing calls).

### Summaries and generics

`Types::Summaries` caches `(file, Item#object_id, def text fingerprint, fact key,
self, args[, block value])` → return and yield types, keyed by `Item#object_id`
and the def's own range hash (`Typing#range_fingerprint`) instead of file
revision or byte offsets so unaffected and shifted defs survive body and
in-place plain-def edits. A read graph (`@reads`/`@dependents`) tracks
called defs and call names so `invalidate_file` / `invalidate_summaries`
drops changed defs and their transitive readers. The fact index keeps the
summaries of items that share a location apart: the members one `{% for %}`
generates, and the two overloads of one `delegate`. `Infer#summary` binds
params (`param_args`) and the block value (`yield_value`), then runs an
inner `Infer` in `summarising` mode. Strongly connected components (direct
and mutual recursion) are discovered on the fly via Tarjan SCCs and iterated
to a fixed point (`solve_scc`, `MAX_SCC_ITERS = 4`, `MAX_SCC_SIZE = 256`,
with `Pending` as the initial seed and `rollback_scc` on cooperative aborts)
before committing cycle members to `@cache`. `Pending` (`ty.cr`) vanishes
from unions, doesn't end control flow, and reads as unknown. Per-(def, receiver)
shapes track live `Key`s in a `Set` cleaned on drop; over `MAX_SHAPES`,
return summaries keep the block value (a missing one makes `yield` Pending)
and yield summaries keep the argument types.
Summaries also record the `with x yield` receiver (`Summary#with_self`),
which becomes the implicit `self` of the caller's block (`@block_self`,
`Infer#with_self_at` for completion).
Locals used in proc literals or captured blocks (`@captured`) are solved
twice: the second solve gives every assignment their joined type and
skips truthiness narrowing for them. `method_groups` drops defs that a
later same-key def redefines (`Infer.redefines?`); `previous_def`/`super`
resolve through `redef_call` using `current_def`.
`@[Primitive]` defs without a return type are typed by `primitive_return`
instead of their empty bodies; bodies with a `return` inside `{% %}`
summarise to unknown.
Budgets: depth 12, 16 shapes per (def, receiver), 20k summaries per
scope (`@call_computed`), SCC size 256 / 4 passes. `Infer#contract` covers
stdlib methods whose types come from macros. Constants: `const_expr_type`;
big tables via `truncated_value`.

### Workspace identity

- `Index::View`: project (resolved entries from `Project.resolve_entries`,
  else `src/`), nested projects,
  spec programs (spec files grouped by their top `spec_helper`, like
  `crystal spec`; support files under `spec/` join the program that
  requires them), per-file views for scripts/loose files, a library
  view (all indexed files) for stdlib/shard files outside the project. One DefMap and one
  `IDE::Typing` per view.
- `Semantics::DefId` = file + item index path. `Item#move_to` keeps it
  and the DefMap's sites valid across body edits.
- `Index#files_with_word`: hashed identifier words of workspace files.
- `IDE::References`: target at cursor (def header, call, constant
  path, ivar) → candidate files (word index ∩ program) → exact or
  possible references; `rename_plan` (override family, refusals);
  incoming calls group exact references by enclosing def.
- `lsp/code_actions.cr`: quick fixes from compiler diagnostics only.
- `lsp/job.cr` (Phase 10): references/rename/incoming calls run as
  jobs on fibers; `References` calls a checkpoint per candidate file and
  body (cancel, budget, `Fiber.yield`). Cancelled by `$/cancelRequest`,
  by edits of files the job read, and by any declaration edit.

### Multi-root

- `Server#indexes`: one `Workspace::Index` per workspace root (folders
  mapped to their project; the primary one first). `Server#index` is
  the index of the current fiber's scope (`with_index`), else the
  primary one: `request` scopes document requests with
  `index_for(file)` (longest root containing the file; else the last
  index a workspace document used, when it has the file; else the first
  that has it). Jobs and deferred blocks keep the scope of their fiber.
- Edits, closes and watched files update every index concerned
  (`indexes_touching`). `Index#seed`: library item trees of the earlier
  indexes, reused while size and mtime match (`seeded`/`parsed`).
- Compiler: `compile_dir(path)` (nearest `shard.yml`, climbing out of
  `lib/<shard>`; else the root) picks the toolchain, entry points and
  facts exporter; `Checker` takes a toolchain per entry. Facts are kept
  per entry and merged into the index whose root holds the entry.
- `didChangeWorkspaceFolders`: `add_root` (+ facts, checks, warm-up),
  `remove_root` (index, typings, jobs, `forget_root`:
  `Checker#forget` clears diagnostics only that root reported).
- Other names of a root's files (Phase 15): a root keeps the client's
  name; `VFS#alias_dir` maps its real path to it (`add_root`), and
  `alias_file` one document opened through a symlink into a root
  (`Server#alias_document`, on `didOpen`). `VFS#canonical_uri` applies
  them in `id_for`/`file?`; `Server#canonicalize` rewrites
  `textDocument.uri` once per message (`dispatch`). Files interned
  before their alias keep their id (re-keyed). Aliases outlive their
  folder; `VFS#claim` turns one around when the folder comes back under
  its other name. Compiler diagnostics are published under canonical
  URIs; `@published_uris` clears a file's old URI when its name changes.

### Snippets and require completion

- `IDE::StatementSite` (`statement_site.cr`): is the word at a statement
  start, and in which scope (top level, type, enum, def, dynamic)? On a
  parse with the word replaced by a placeholder; nil after any earlier
  parse error.
- `Completion` (`completion.cr`): `do_snippet` (block parameters of the
  call the parser attaches `do` to), `case_snippet` / `case_branches`
  (subject type of the `case` around a patched `in <placeholder>`),
  `structure_snippets` (`DEFINITION_SNIPPETS` with allowed scopes,
  `CONTROL_FLOW_SNIPPETS`). Multi-line snippets are written relative to
  the line with `\t` and sent with `insertTextMode: adjustIndentation`.
- `IDE::RequireCompletion` (`require_completion.cr`): context from the
  line text; local/stdlib/shard listings; every item resolved back
  through `RequireResolver`. `Completion#file_summary` describes indexed
  files only.

### Editing UX

- `LSP::Settings` (`lsp/settings.cr`): one key table → defaults, type
  checks, `didChangeConfiguration`, `docs/settings.md`.
- `IDE::AccessorTarget` (`references.cr`): members one accessor macro
  argument generates, searched/renamed as one symbol. Setter calls
  resolve through `Infer#setter_value`; `&.name = v` is lowered to a
  `name=` call; `Infer#initialize_resolution` links `Foo.new(k: v)` to
  `initialize` (record fields).
- Completion shapes (`completion.cr`): `shape_member` (setters,
  operators), `with_block` (`Typing#block_param_names`). Items omit
  optional fields rather than sending `null`.
- `IDE::TypeParams`: type params and `forall` variables at a constant
  (CST scoping like the compiler), checked before constant resolution;
  supports references and rename across reopenings (`TypeParamTarget`).
- `IDE::AliasDisplay` & `IDE::HintFormat` (`hint_format.cr`): alias
  spellings for hints/hover (`type_info.cr`), from written types through
  flow (never part of inference), plus union-boundary / hard truncation via
  `inlayHints.maxTypeLength`. `TypeInfo#inlay_hints` pre-filters bodies by
  hintable local/block-arg ranges before calling `infer_body`.

### Startup and caches

- `Index#load` → `index_files`: a work queue over a parallel execution
  context; workers read, look up the cache (`Store#lookup_unchanged` by
  size + mtime, else `Store#lookup` by size + content hash for
  stdlib/shard files; `Local#lookup` by size + mtime for the rest), else
  parse and lower, then resolve requires and collect word sets. The
  source walk lists directories through `Project#children`
  (`Local#children`: `dirs.pack`, names by directory mtime). The indexing fiber adds entries, queues new requires and
  hands misses to their layer; `flush_cache` writes packs after `load`
  and at shutdown.
- `Cache::Pack` (`SCHEMA = 8`) layout, `PackKind::Expansions` sibling packs
  (`<pack>.expansions.pack` in `Cache::Store` for stdlib and shard depth-0
  expansions, hydrated lazily into `Index#expansion_cache` on miss and logged
  in `index ready`), and `Cache::BUILD_ID` (`src-<digest of src/>+ts-<grammar>`
  via `tools/build/build_id.sh`): see
  [persistent-cache.md](design/persistent-cache.md).
- Compiler facts per entry point are pre-filtered by
  `CompilerFacts.filter_source_defs`, merged and `prepare`d on an `Isolated`
  execution context (`clear-ls-entry-facts`), saved to
  `.clear-ls/cache/facts.pack` after every check, and applied on
  `initialized` (`restore_facts`) before the first check; per-file digests
  still drop facts of changed files. The stdlib facts pack is read there too
  and `prepare`d on an `Isolated` execution context (`clear-ls-stdlib-facts`),
  then given to the indexes (`restore_stdlib_facts`). Export:
  `export_stdlib_facts` after a completed check, once per key and session.
- `lsp/warmup.cr`: after indexing, a fiber infers workspace project and
  grouped spec views (`Index#warmup_files`, excluding loose scripts) while
  the server is idle (300 ms without messages, no job), reading closed files
  transiently and restarting on declaration changes. Cold view `DefMap`
  builds triggered by warm-up arm a `Cooperative` yield hook
  (`Cooperative.checkpoint_now`) so interactive requests are never blocked
  behind large spec-view builds. Each body runs in
  100 ms `Cooperative` slices (`MAX_SLICES = 200`, aborting and resuming from
  cached summaries so interactive requests never freeze). Complete files set
  `mark_call_facts_complete` only when all bodies fit; `Typing#call_facts`
  is read directly by `References#method_refs` without pinning `Infer`
  objects or closed files in VFS.

### Type definition and range formatting

- `IDE::TypeInfo#type_at`: the type under the cursor through the hover
  paths (`local_type`, `ivar_type`, `self_type_at`, `literal_type`,
  `call_at`). `Navigation#type_definitions` maps it to sites: unions per
  member, metaclass to its instance, tuple/named tuple/proc to their
  structs, generic arguments not followed; a type's first site plus the
  first in each other workspace file (library reopenings skipped).
  `declaration` is answered by `definition`.
- `lsp/formatting.cr`: `rangeFormatting` formats the whole buffer;
  `Server.line_hunks` (Myers line diff) gives every hunk and
  `hunks_in_range` keeps those touching the requested lines, growing the
  window over each kept hunk. `formatting` still sends one
  prefix/suffix edit (`line_diff`).

### Annotations

- `IDE::Annotations` (`annotations.cr`): the compiler's annotations
  (doc, targets, arguments with type and position). `Analysis` hovers a
  built-in from it (a declared one keeps its source doc), and resolves
  `@[Primitive]`/`@[Flags]` at the top level like the compiler.
- `IDE::AnnotationContext` (`annotation_context.cr`): name or argument
  position of the cursor inside `@[…]`, by scanning the text back to
  `@[` (half-typed annotations are `ERROR` nodes).
- `IDE::AnnotationArgs` (`annotation_args.cr`): arguments of an
  annotation type from tables only: `Annotations::BUILTINS` (top-level
  compiler annotations) and `Annotations::STDLIB_ARGS` (`JSON::Field`,
  `YAML::Field`, `URI::Params::Field`, `*::Serializable::Options`,
  applied only when every declaration is in the stdlib). Docs are not
  parsed. Used by `Completion#annotation_args` and
  `Analysis#annotation_arg_hover`.
- `DefMap#lookup_path_raw` follows an alias in the middle of a path
  (`ADI::Register`), as the compiler does.

### Constants, docs, generic class methods

- `TypeInfo#const_hover` (first in the hover chain): `NAME : T` from
  `Infer#constant_type`, the value's first line, the doc.
  `Types::CompilerConstants`: the 15 constants of
  `compiler/crystal/program.cr`, used by `Infer#const_type` after the
  source lookup, `Analysis#compiler_constant_at` and
  `Completion#type_items`; a source declaration wins.
- `Infer#open_owner_params`: a class method called on a bare generic
  (`Array.new(3) { "x" }`) binds the owner's params from the
  arguments (`arg_bindings`, through a generic ancestor with
  `as_ancestor`) and the block's value (`free_var_bindings`); with an
  argument of unknown type they stay unknown (`close_owner_params`).
  `Param#call_name` drops `@`/`@@` (named args to `@x` params).
- Docs: `:ditto:` in `Items::Lower#doc_for` (the last doc of any def,
  macro, fun, constant or `$var`, as `check_ditto`); `IDE::Docs.for`
  for everything shown (`:nodoc:`, `:showdoc:`, `:inherit:`, a
  doc-less def from the previous overload or the ancestor).

### Constructors, ivar hints, macro hover

- `Types::Constructors.of(map, id)` (`types/constructors.cr`): the
  `self.new` defs of the type and its superclasses, one generated `new`
  per `initialize` of the nearest class that has one (its `site` is the
  `initialize`), `new()` (no site) when there is none; a `self.new`
  with the same params replaces a generated one. `Infer#method_groups`
  uses it for `new` on a metaclass, so `initialize` sites appear in
  `new`'s resolution: `Constructors.generated?(match)` tells them
  apart, `Constructors.as_new(sig)` prints them (`@x` → `x`).
  `Infer#constructor_return`: a generated match gives the instance
  (`instance_from_initialize`), a `self.new` its declared return or
  its body's summary (`declared_return`: the owner's instance keeps
  `bound_self`). `value_text_type` leaves `X.new` unknown when the
  call definitely matches a custom `self.new` (`custom_new?`).
- `CallResolver#restriction`: a class method of a bare generic
  receiver (`Set.new([1])`) keeps the owner's own params free.
- `TypeInfo#ivar_hints`: hints after ivar/cvar items from macros
  (accessors, `record`) and class-body `@x = v`, typed by
  `Infer.ivar_type`; `DefMap#types_in(file)`.
- `TypeInfo#accessor_macro_hover`: on the macro name `method_hover`
  first (`macro Object#property(...)`); on the declared name the
  generated defs with the ivar's type (`typed_accessor`).
- `Typing#generator(site)`: the macro behind a generated def (the
  accessor/`record` call around a macro item; for a compiler fact the
  expanding call at its location, `include Hook` → `Hook.included`).
  `TypeInfo#generated_note` and signature help add "generated by
  `X`".

### Macro expansion, value calls, and return annotations

- **Declaration-level macro expansion (`DefMapBuilder`):**
  `Items::ItemTree` records `MacroCall`, `InlineMacro` (`For`, `Expression`,
  `Statement`, `CondIf`, `Begin`), and explicit statement `order : UInt32`.
  `DefMapBuilder` runs a single-pass program-order DFS walk (`prelude` →
  view roots → `require` at statement order), building `DefMap`
  incrementally (with selective hierarchy/path cache invalidation, incremental
  `@subtypes_index` updates, and cached single-annotation digests) and
  expanding declaration macro calls, inline declaration
  macros, and Crystal hooks (`inherited`, `included`, `extended`,
  `method_added`, FIFO `finished`) via `Macros::Expander` +
  `DeclHost`/`DeclTypeRef`/`UnionTypeRef` over the partial `DefMap` (with
  `DeclTypeExpr` parsing unions, nilables, pointers, metaclasses, aliases, and
  instantiated fixed-arity generics, deduplicated `HostRead` dependency
  logging, and depth/step/output budgets). Expansion fragments lower with
  `skip_dynamic_fallback: true` and lazily lower a dynamic `{% if %}` /
  `{% begin %}` node via `Items::Lower.lower_inline_fallback` only if
  expansion fails; transient expansion and `parse_ranges` CSTs are
  deterministically disposed on exit unless seeded into `ExpansionStore` or
  pinned by a `NodeV` committed to `DefMap#constant_values`
  (`Macros.collect_node_trees`). Inside background jobs and warm-up,
  `DefMapBuilder#build` yields cooperatively every ~5 ms via `on_yield`
  (`Index#on_build_yield` → `LSP::Job.checkpoint` /
  `Cooperative.checkpoint_now`), with single-flight per-`View` waiting and
  `@tree_generation` retry/discard if edits arrive mid-build. Mutated compile-time
  constant containers (`ArrV`, `HashV`, `NTupV`, `TupV`) are staged per
  expansion on `DeclHost` and committed atomically on success to
  `DefMap#constant_values` keyed by `{declaring_type_id, name}`, with
  `DeclTypeRef` resolving the active `DeclHost` from `interp.host` and
  `PathRead`/`TypeMetaRead("constant")` hashing `Macros.value_digest`.
  `Macros::SpanMap`
  (`Exact`, `CallSite`, `MacroDef`) maps expanded ranges back to real
  `FileId`s; `Exact` block ranges (`{{ yield }}`, `NodeV` args) register
  into `DefMap#mapped_namespaces` so `DefMap#namespace_at` resolves `self`,
  ivars, and constants inside DSL macro blocks. `DefMap#expansions`
  (`ExpansionStore`) stores expansion text and `SpanMap` with a lazy LRU
  cache of parsed CSTs (`MAX_TREES = 256`). `IDE::Typing#def_node` reads
  synthesized macro defs from `ExpansionStore`, `Exact` yielded defs from
  the real file's CST, and falls back to `DefMap#attached_facts` when a
  macro-generated def body still contains unexpanded macro syntax.
- **Selective built-in fast path (`Items::Lower` / `DefMapBuilder`):** plain
  no-block accessors (`getter`, `setter`, `property`, `getter?`,
  `property?`, `class_getter`, `class_setter`, `class_property`,
  `class_getter?`, `class_property?`) and `forward_missing_to` stay on the
  zero-cost built-in fast path (Level 2 in the design record), shadowed
  automatically when a user defines a
  non-empty macro of the same name. `record`, bang accessors (`getter!`,
  `property!`, `class_getter!`, `class_property!`), and block-form accessors
  prefer real macro expansion whenever a non-empty macro body (including
  stdlib) is in scope, suppressing built-in items on success and falling back
  fail-closed to built-in items (with nilable bang ivars `@x : T?`) if stdlib
  is absent or expansion fails/hits budget. `ASTNode#doc` extracts leading
  doc comments so expanded `record` fields retain docs.
- **Expansion caching:** `Workspace::Index#expansion_cache`
  (`ExpansionCache`, LRU, 16,384 entries / 64 MiB) caches depth-0 macro
  calls, inline macros, and argument-free hooks across `DefMap` rebuilds,
  validated by `(macro_fingerprint, call_text_hash, HostRead log)`.
  Expansions that mutate constant containers (`Expansion#mutates_constants?`)
  are excluded from `ExpansionCache` and `try_update_in_place` so rebuilds
  replay mutations cleanly in program order while read-only consumers stay
  cached and validate against `Macros.value_digest`.
  `Cache::Store` persists eligible stdlib and shard depth-0 expansions
  (empty or `FlagRead`/`VersionRead`-only `HostRead`s) in `SCHEMA = 8`
  `PackKind::Expansions` sibling packs (`<pack>.expansions.pack`), hydrated
  lazily on miss.
- **Value-position macro calls (`Infer#expansion_call_type`):** a call
  resolving only to macros is evaluated lazily on demand during inference
  (`Macros::Expander` via the `macro_expander` callback Typing owns:
  `macro_node` finds the `macro_def`, an expansion-text cache bounds the
  work, `MacroHost`/`MacroTypeRef` give `@type` and whole-program path
  resolution over the finished DefMap with no "defined before" check, reading
  declaration-time `DefMap#constant_values` with `DeclTypeRef`/`UnionTypeRef`/`ParamTypeRef`
  rebound to `MacroTypeRef` (using `TypeTable#raw_union` so macro unions stay
  unmerged) and keeping any expression-time mutations local to
  that expansion, scoped
  to the receiver's instance type or the caller's self — the compiler's
  `expansion_scope`) and typing the expansion in the caller's scope — a
  synthetic `def __expand(<live locals>)` whose params carry the call-site
  flow types. Fails closed on `@def`, `@type.instance_vars`,
  `@type.class_vars`, `run`/`system`/`env`/`read_file`, and unsupported
  methods. Needs `with_tree` (the caller's call node is found by range) and
  `file`; file-level bodies skip type-body calls (`getter`, `record`),
  `Summaries#expansion` cuts recursive expansions to Pending and failures
  answer unknown.
- **Inline `def`-body macro expansion (`Infer#summary`, #60):** when
  summarizing a `method_def` whose body (or `rescue`/`else`/`ensure`)
  contains non-plain inline macro directives (`{% begin %}`, `{{ }}`,
  `{% for %}`, `{% %}`, `{% verbatim %}`, or non-`flag?` `{% if %}`),
  `Infer#summary` lazily calls `IDE::Typing#expand_def_body`
  (`Macros::Expander#expand_def_body` over `MacroHost` with `@type` bound to
  the instance receiver `c.self_type`, `@def` bound to the `method_def` node,
  `@top_level`, `owner_ns` fallback, `c.match.bindings` +
  `free_var_bindings`, and compiler-injected `Tuple`/`NamedTuple` `T` as
  `TupV`/`NTupV`), parses and lowers the expanded def with bounded per-body
  step/output caps (`20_000` steps / `64 KiB`), and caches results in
  `@def_body_expansions` and `Summaries#get`. Failures (e.g.
  `@type.instance_vars`, `run`, budget caps) fall back cleanly to the
  unexpanded body.
- `Infer#method_groups_all`, metaclass receiver: after the `self.`
  defs and the `extend`ed modules, `macro_sites` adds the macro items
  of the receiver's instance ancestors (and `Object`'s for a module),
  as the compiler's `Type#lookup_macro` / `Call#in_macro_target` do.
  Macros are instance members here but metaclass members in Crystal,
  and a type body's `self` is the metaclass, so a type-body call
  (`namespace :dian`) only finds them this way. When both are found,
  the nearer level in `map.ancestors` wins and a macro wins at its own
  level; it then replaces the `self.` and extended defs (`extend` is
  not on the instance parents, so it hides no macro).
- `Infer#declared_return`: a return annotation is a restriction. A
  source def with a body returns the body's summary when the annotation
  has subtypes (`narrowed_by_body?`, so the summary budget stays safe)
  and the body is strictly narrower (`subtypes?(body, declared)` and
  not `subtype?(declared, body)`, which keeps a bare `Hash` from
  replacing `Hash(String, JSON::Any)`). The summary takes the call's
  bindings (`free_var_bindings`) first; an open result keeps the
  annotation. So do abstract defs, macro/fact items, bodyless stubs
  (`body_statements?`), unknown/pending/`NoReturn` summaries, and defs
  that a descendant of the receiver type overrides
  (`overridden_below?`: inference does not tell exact from virtual
  receivers, and only the annotation covers every override).
- `Infer#builtin_typed?`: calls typed by `builtin_return` or the
  `primitive_op` fallback (number operators, `Proc#call`).
  `TypeInfo#method_hover` without a match prints
  "compiler-defined (no source declaration)" for those and
  "no declaration found on `T`" otherwise: a setter's type is its
  value's, so a type alone does not prove a built-in.

### C bindings

- `Project.with_target_path` / `lib_c_target`: `lib_c/<arch>-<os>` on
  `crystal_path`, as the compiler's `CrystalPath#add_target_path`.
- `Items::Lower#lower_top`: `{% skip_file %}` guards the rest of a file
  with the negated condition.
- `Infer#lib_member_call` records the matched fun / `$var` / field as
  the call's `Unique` resolution (`record_c_target`), so `call_at`,
  call facts, references, rename and signature help treat it as a
  method. `TypeInfo#c_decl_markdown` / `c_decl_hover` format C
  declarations; `Completion#c_member_items` lists a lib's funs and
  globals or a C struct's fields.
- `IDE::PseudoDocs` (`pseudo_docs.cr`): pseudo-method and `Void` /
  `NoReturn` docs read from the stdlib's `docs_pseudo_methods.cr`.
  `TyKind::Void` for an undeclared `Void`.

### `{% if %}` branches

- `Syntax::Tree#macro_branch(body)`: a branch body holding only
  `macro_content` is parsed as code once (`parse_ranges`) and kept in
  the tree (locked cache). The branch tree's root has the branch body
  as `Node#parent` (a `WeakRef` back to the outer tree: a cycle of
  finalizable objects is never collected), so parent walks reach the
  enclosing `def` and type.
- `Tree#node_at` replaces `tree.root.descendant` everywhere: inside a
  plain branch it returns the branch tree's node. `Tree#walk_code` is
  `root.walk` that walks branches in their own parse; whole-tree walks
  looking for code use it (semantic tokens, references to constants
  and ivars, return hints, inlay-hint bodies, document links, the
  warm-up). `Items::Lower` takes plain branches from the same cache.
- `HIR::LowerBody#lower_macro_if`: `ExprKind::MacroIf`, one child per
  branch (`Seq`, `Missing` for `{{ }}` / `{% for %}` / `{% %}` inside,
  `Nop` when empty), each with `Expr#cond` (its condition and the
  negated earlier ones; `Items::Cond.parse`). Branches share the
  enclosing scope.
- `Flow::Builder` (with `DefMap#flags`): the branch whose condition is
  true is lowered in the flow and is the `{% if %}`'s value; the others
  start in blocks without predecessors whose `fallback` is the block
  before the `{% if %}`. With an unknown condition no branch flows.
  `Infer#binding_type` counts an unreachable assignment only for a
  local with no reachable one.

### Compiler integration

- `Compiler::Job`: subprocess with timeout and cancel. `wait` yields, so
  only spawned fibers call it.
- `Output`: JSON error frames on stderr, text warnings.
- `Toolchain`: check/expand/format commands; `EntryPoints` backed by
  `Workspace::Project.resolve_entries` (`compiler.entries` → `shard.yml`
  targets → conventional `src/<name>.cr`, with once-per-root warnings when
  paths are missing or no entry exists in a `shard.yml` project).
- `Checker`: debounces and supersedes per entry point, merges per file,
  and clears files that became clean.
- `Exporter`: the `macro finished` source plus `Facts.parse`; each method
  line has its header, `abstract?` and the materialised body as an escaped
  literal. `Facts.parse` unescapes the body and drops one that is not a
  literal.
- `Workspace::CompilerFacts` merges facts into the DefMap
  (`DefMap#add_synthetic`), parsing headers once per facts object.
- LSP side: `diagnostics.cr`, `formatting.cr`, `expand.cr`.
  didOpen republishes known problems; fact changes send
  `workspace/inlayHint/refresh` and `semanticTokens/refresh`.

## Known limitations

Not tied to a phase (phase-specific gaps are listed under each phase in
the archived [roadmap](../archive/roadmap.md)):

- Items: file-private types not scoped. `delegate` and `def_equals*` expand
  through declaration macro expansion when stdlib macros are in scope (with
  `delegate`'s unemitted/yielding forwarding overload still aided by
  `fact_yields?` / compiler facts where needed). `@x = v` in def bodies and
  `def f(@x)` params become `Origin::Assigned` / `Origin::Param` ivar items
  (typed by `Infer.assigned_ivar_type`), so editing such a line rebuilds the
  DefMap.
- Inside method bodies being edited directly (`Typing#infer_body`), macro
  code is analysed only in plain `{% if/unless/elsif/else %}` branches (a
  branch with `{{ }}`, `{% for %}` or `{% %}` inside, `{% for %}`,
  `{% begin %}` and `{{ }}` stay `Missing`, and so do `macro` def bodies).
  At call sites, `Infer#summary` lazily expands inline macro templates inside
  summarized `def` bodies (`@type`, `@def`, generic/forall params,
  `Tuple`/`NamedTuple` `T`), failing closed on `@type.instance_vars`,
  `@type.class_vars`, external builtins (`run`/`env`/`read_file`), or budget
  caps. (At declaration level, `{% for %}`, `{% begin %}`, `{% if %}`, and
  `{{ }}` expand in `DefMapBuilder`.) With a non-`flag?` condition during
  direct body analysis, no branch flows into what follows; a local assigned
  only in an inactive branch is one binding with the others, so a read after
  the `{% end %}` is a local with no type (the compiler sees a call).
- Unannotated defs are typed by the matched def's body only: an
  override in a subclass of the receiver type is not joined in
  (`virtual_return` does that for abstract defs only), so `h.storage`
  with `h : Holder` takes `Holder#storage`'s body type even when
  `SubHolder#storage` returns another type. Annotated defs keep the
  annotation in that case.
- Module instance methods: `self` inside a module def is the module type,
  not "any includer".
- Inlay hints don't cover parameters.
- The first start of a project, and starts after a clear-ls or Crystal
  upgrade, parse everything (~0.6 s, ~0.85 s on Marten); requires are
  resolved on every start.
- Compiler facts from the cache can be stale when the file that caused
  them changed while the server was off (e.g. a subclass that a
  `macro finished` in another file iterates); the first check fixes them.
- Stdlib members that do not expand directly from source (`Enum#to_i8`,
  number operators like `Int32#+`, and def-body macros) come from the stdlib
  facts: none before the first check of the first session (then from the
  global pack), and none with `compiler.enabled` or `compiler.facts` off.
  Only a header without a return type keeps its body in the stdlib export,
  so `"x".colorize.red` (an annotated, body-less fact) is still untyped. A
  body the compiler prints as macro code (`{% for %}`, `{{ }}`) or as a
  primitive stub is not exported either: such a method keeps its annotation
  or stays unknown. Nothing is published from a fact-only, attached-fact, or
  non-exact synthesized macro body: no inlay hints, no outgoing calls
  (caller code inside `{{ yield }}` exact-source blocks does publish normal
  features). Facts from a loop point to the loop (`{%`) and have no doc.
- Typedefs act as subtypes of their target (`DefMap.typedef_target`);
  completion also lists target methods that fail through the typedef
  (`abs`).
- The stdlib export compiles the whole stdlib at once: a stdlib
  `{% if %}` that depends on another loaded file could give a fact that
  is wrong for a program that doesn't load that file (not seen yet). A
  stdlib `macro finished`/`inherited` hook that defines stdlib methods
  because of project types is in neither kind of facts.
- A hand-written `macro method_missing` is not followed (its output
  needs macro evaluation; Marten's `Conf::Env#development?`).
  `forward_missing_to` with another target form (`@a || @b`, a method
  with arguments) is not followed either. Forwarding needs an explicit
  receiver of one named type: not for unions, implicit `self` calls or
  operator assignments.
- One thread: long requests (references, rename, incoming calls) are
  `LSP::Job`s that yield at checkpoints; other requests still run one
  at a time.
- References, rename and call/type hierarchy stay within the index of
  the file they start from: a path dependency opened as its own folder
  is a library file in the app's index (renames into it are refused).
  `crystal env` runs in each root (a version manager's per-project
  Crystal is used for its index and `CRYSTAL_PATH`); `compiler.path` is
  one setting for all.
