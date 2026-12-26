# Gotchas

Pitfalls that cost real debugging time. Read the section for an area before
changing it. Grammar quirks are in
[tree-sitter-grammar-notes.md](tree-sitter-grammar-notes.md).

## Native memory and threads

1. **Keep native owners alive.** `TSNode`/`TSTreeCursor`/`TSParser*` don't
   keep their Crystal wrapper alive; optimised multi-threaded builds
   finalised trees mid-walk. Call `Syntax.keep_alive(obj)` after the last
   raw use (see `node.cr`, `tree.cr`).
2. **Crystal blocks capture method-level locals.** A `parser = ...`
   anywhere in a method is one variable for every `ctx.spawn` block in it,
   i.e. one TSParser used by all threads (crashed every parallel load).
   Worker bodies live in separate methods (`Index#parse_worker`).
3. `ts_language_version` was removed in Tree-sitter 0.26; the binding's
   `Language#abi_version` fails to link if called. Use
   `Syntax::Grammar.abi_version`.

4. **libc arenas keep freed Tree-sitter memory.** Trees parsed on
   parallel workers are freed into those threads' malloc arenas, which
   glibc doesn't return to the OS: RSS stays at the peak. `Memory.trim`
   (`malloc_trim(0)`, ~20 ms) after indexing and after long jobs.
5. **No cycles between finalizable objects.** Boehm GC never finalizes
   a cycle (it prints `GC Warning: Finalization cycle`), so both native
   trees leak. A `Tree#macro_branch` tree points back to its outer
   tree with a `WeakRef`.

## Grammar

- Punctuation is tagged with fields: use `Node#field`, which skips
  anonymous nodes.
- Grammar `extras` (`comment`, `heredoc_body`, `loc_pragma_*`) can appear
  as named siblings between any two tokens. `Node#named_children`,
  `#named_child`, and `#named_child_count` skip `#trivia?` by default;
  use `#raw_named_*` when comments or `heredoc_body` siblings are needed.
  Don't use bare `#extra?` to detect trivia: Tree-sitter also marks
  `ERROR` nodes `extra?`.
- `class_def` degrades to `ERROR (constant) ...` around half-typed `x.` or
  `if x`, while `y = ` and unclosed `def foo(` stay contained (with `def
  bar` surviving as a sibling) because `end`/`else`/`elsif`/`in`/`then`/
  `rescue`/`ensure`/`when` are reserved words.
- Grammar `reserved.global` reserves `end`, `else`, `elsif`, `in`, `then`,
  `rescue`, `ensure`, and `when`, with `reserved('none', $.identifier)`
  only at genuine name sites; `param.extern_name` stays reserved so
  unclosed `def foo(` cannot swallow `end`, `block_body_param` /
  `block_body_splat_param` use a `block_param` set (all reserved words
  except `when`) plus a narrow `WHEN_DOT_RECEIVER` token (`when.<ident>`,
  no whitespace) so stdlib `type_guess_visitor.cr` (`|when|` /
  `when.body`) parses cleanly, and only modifier `rescue`/`ensure` remain
  external tokens while clause `rescue`/`ensure` use bare literals.
- `x || return` parses `return` as an identifier/call.
- `{% %}` bodies are opaque `macro_content`. Plain `{% if %}` branches
  are reparsed on use (`Tree#macro_branch`): find nodes with
  `tree.node_at(...)`, not `tree.root.descendant(...)`, which stops at
  the `macro_content`. Nodes from a branch have a different `#tree`;
  their `#parent` leaves the branch at its root.
- `index_call` method text is `[` (normalised to `[]`, `[]?`, `[]=`).

## Crystal language and specs

- `abstract`, `out`, `lib`, `fun` are reserved words: they can't be param/var names.
- `include` in a spec file leaks into every spec file. Shared spec helpers
  must not be `private`, and they live in `spec/support/`.
  Because of that, a short name such as `Job` resolves through whichever
  `include` the compiler saw first (`Compiler::Job` or `LSP::Job`), and
  moving spec files changes it: name ambiguous types in full.
- `make spec` / `crystal run` need `CRYSTAL_CACHE_DIR` and
  `PKG_CONFIG_PATH=build/pkgconfig` (the Makefile exports both). For ad-hoc
  scripts, see [development.md](development.md#ad-hoc-scripts).

## Inference

- `lib` and `out` are reserved words in Crystal code too (not just as
  params): `lib = ...`, `out = [] of X` fail to parse in clear-ls's own
  source.
- Summary shapes: over the per-def cap, return summaries must keep the
  caller's block value (else `yield` is Pending and `if v; yield v; end`
  becomes Nil) and yield summaries the argument types (Phase 8, O4).
- The book fixtures reuse class names across files; `book_diff.py`
  indexes each one alone. Ad-hoc probes that put several in one project
  merge their members.

- Closure blocks re-enter `Enter` each iteration and reset block locals;
  `own_scope?` distinguishes `&.foo` blocks (no scope) from real ones.
- Completion/signature help analyse patched copies that reuse the file
  id with a derived revision: call `Typing#infer_at(..., cache: false)`
  for them, or two different patches of one revision share results.
- `&.a.b` lowers to `b` with receiver `a`, both implicit-object calls;
  only the outermost call's parent is the block.
- The compiler narrows only locals (`if @a` leaves `@a` nilable); clear-ls
  does the same on purpose.
- Rebuild probe binaries after source changes before comparing numbers.
- A file body spans every namespace of its file: use the program as its
  namespace and look constants up at the expression (`type_body_ns`);
  `namespace_at(file, 0)` is inside a type declared on the first line.
- Explicit-receiver defs (`def Foo.bar`) attach to the resolved receiver in
  `DefMap#add_member` (tracked in `@member_owners` for `DefMap#owner_of`).
  Only real-file / exact-source defs enter `@explicit_def_sites` over
  `name_range.start..range.end` so the receiver token still resolves in
  the enclosing namespace and non-exact macro call sites stay in their
  caller namespace.
- A file body starts at its first item, so a file opening with `def`
  has a file body and a def body with the same start. Key and dedupe
  bodies by `body.range`, never `range.start`, and get the file body
  with `Bodies#file_body`, not `at(0)` (that is the leading def).
- `DefMap#lookup_path` follows aliases (what inference wants);
  navigation uses `lookup_path_raw` so `Env` stays `alias Env = ...`.
- The program has ancestors (top-level `include`): resolve the include
  paths with `program_path`, not `lookup_path` from the program, which
  would consult the very list being built.
- Probes need a Typing per program view (`Index#def_map_for(file)`): a
  stdlib file outside the project's closure is seen through the library
  view (all indexed files), a script through its own.
- A summary is keyed by `(file, Item#object_id, def text fingerprint, fact
  key, self, args)` rather than byte offsets or file revision so unchanged
  or shifted defs keep their summaries across edits (`Index#update_with_changes`
  must run before `Typing#invalidate_summaries` so `Item#move_to` updates
  ranges first). Members of one `{% for %}` and the two overloads of one
  `delegate` share a start, so the fact key (`Item#fact_key`) is what
  tells them apart; drop it and they read each other's summaries. Facts
  store `index + 1`, so the first fact is not taken for a source item.
- A compiler fact's body is parsed as `def <header>` plus the body, in its
  own text (`Typing#fact_node`). The header is the exporter's text, so it
  cannot differ from what the parsed signature would rebuild. Ranges in
  it are offsets into that text, never into the client's file: only its
  return/yield types may leave.
- `yield *xs` needed its own lowering: without a `Splat` node the yield
  types were unknown (the argument list is not always an `argument_list`).
  A block's `|*args|` binding collects a tuple of the block's arguments
  (marked by `HIR::Binding#splat?`).
- **Metaclass dispatch (`MethodMatch#class_method`).** Never use
  `sig.try(&.receiver)` alone to test for metaclass dispatch: `extend`ed
  module class methods (`module ClassMethods; def create; new; end`) have
  `sig.receiver == nil`. Carry `class_method : Bool` on `MethodMatch`,
  key `Summaries#get` by `body_self` (so a module both `include`d and
  `extend`ed on the same type gets distinct summaries), and resolve
  generic `extend` bindings via `TypeTable#class_generic_bindings_for`
  separately from instance `include_refs`.
- **Parameter default flow (`HIR::ParamDefault` / `Flow::OpKind::BindDefault`).**
  Keep each default's evaluation in its optional `goto(def_b, after)`
  branch so a raising default (`NoReturn`) does not kill later defaults or
  the body, and emit `BindDefault` in `after` so the bypass edge's
  `Unknown` seed does not absorb the default type on merge. Don't seed
  `Unknown` into `@binding_types` in `seed_params` (or `final_binding_types`
  joins `Unknown | T` → `Unknown`), don't bind `Nil`-only defaults in
  standalone mode (`def f(x = nil)` would make `if x` infeasible), and
  encode omitted defaulted args distinctly from `Unknown` args in
  `Summaries#get` (`OMITTED_ARG`).
- **Def-body ivar/cvar assignments (`Origin::OpAssigned` & `ivar_init_expr_type`).**
  `||=` / `&&=` read before writing, so `Items::Lower#assigned_ivars`
  emits `Origin::OpAssigned` and `Infer.assigned_ivar_type` excludes it
  from `all_init` (keeping `Nil` inside `initialize`). Def-body RHS
  expressions outside `value_text_type` fall back to cached
  `Infer.ivar_init_expr_type` (`InitKey` includes `fact_key` alongside
  `start`/`name_start` for multi-target and macro-expanded sites; `doc`
  starting with `"self."` selects metaclass `self`; param-referencing
  RHSes wrap with the enclosing def's parameter list; bare local RHSes
  emit `: T` or `?` in `assigned_ivars` to avoid shadowing `self.name`).
- **Inline `def`-body macro expansion (`Infer#summary` / `IDE::MacroTypeRef`, #60).**
  Inside both `def self.x` and instance `def x`, Crystal binds `@type` to
  the *instance* type (`c.self_type`), while the lowered HIR body of a class
  method still runs on `body_self` (the metaclass). `struct Tuple` and
  `struct NamedTuple` declare no `(*T)`/`(**T)` in stdlib source—Crystal
  injects `T` as a `TupleLiteral` (`TupV`) / `NamedTupleLiteral` (`NTupV`)
  of `TypeNode`s; resolve this in `MacroTypeRef.resolve` *before* checking
  inherited generic bindings (otherwise `Indexable`'s `T => Union(?)`
  shadows `Tuple`'s `T`). Also intercept stdlib `Tuple#[](int_lit)` and
  `NamedTuple#[](sym_or_str_lit)` (`Infer#structural_literal_index`) before
  `return_type_of`: once `NamedTuple#fetch` expands its `{% for key in T %}`
  loop, summarizing `NamedTuple#[]` first creates a `Pending` cycle through
  `fetch` whose only non-pending branch is `raise KeyError` (`NoReturn`),
  bypassing the post-summary `partially_unknown?` contract fallback.

## Editors and LSP tests

- Neovim debounces `didChange` by 150 ms; headless scripts must wait longer
  than that after `nvim_buf_set_lines` before a request
  (`tools/nvim/common.lua` `set_line` waits 400 ms). The smoke check
  waited exactly 150 ms until Phase 9 and sometimes completed the
  unedited line.
- Honour LSP result shapes exactly (`outgoingCalls` items have `to` and
  `fromRanges`).
- Run headless Neovim with `-n`, or a crashed run leaves swap files that
  block the next one.
- Neovim's `:e` is didClose + didOpen and drops the server's
  diagnostics on close; the server must publish them again on didOpen
  even when it doesn't rerun the compiler.
- Clients don't re-request inlay hints/semantic tokens by themselves
  when server-side knowledge changes (compiler facts); send
  `workspace/*/refresh` (only if `refreshSupport` was advertised).

## Compiler integration

- A method fact's location is the call that expanded the macro
  (`include Hook`, `make_greet` in the class), not the `def` in the
  macro body.
- A fact's body is `m.body.stringify`, an escaped literal, so keep it
  before the header on the `M` line (a header may contain tabs) and
  unescape it in `Facts.parse` (Crystal has no `String#unescape`, hence
  `Exporter.unescape_body`). Macro-land `StringLiteral` supports `==`,
  `%("")`, `includes?` and `starts_with?` inside `{% %}`, but `next` is an
  error; filter bodies with those.
- `m.body` of a primitive def is a comment (`# primitive: int_add`), of an
  abstract or empty def `""`, and of a `{% for %}` body the loop source.
  All three are left out of the export: a comment body would summarise as
  `Nil`.
- A fact's body only reaches inference when the item is typed: `delegate`'s
  forwarding overload has no `&block` param, so `CallResolver#bind` lets a
  block bind a fact whose body yields (`fact_yields?`) and rejects it
  without one. Both overloads still resolve at one location, so their
  summaries stay apart through the fact key.
- `yield *args` has no textual arity: the `do` snippet takes the count
  from the call's yield summary (`Infer#block_arity`), and a block param
  after a splat (`|*a, b|`) counts from the end of the arguments.
- Errors are JSON on **stderr**; warnings stay text even with `-f json`.
  Columns are codepoints. "expanding macro" frames point to the call site.
  Exporter `puts` output goes to stdout.
- `--stdin-filename` replaces only the main file, so compiler results
  describe saved files.
- `tool expand` ignores cursors in required files unless the file is also
  passed as a source, and never finds hook expansions.
- Macro variables don't survive between `{% %}` tags inside a def body, and
  naming a private type in macro code fails. Keep exporter logic in one
  tag.
- `TypeNode#instance_vars` only works inside a method body (ivars are typed
  late); calling it in a top-level macro is an error.
- Without a `shard.yml` every file is its own program: spec fixtures
  that need cross-file lookups must `require` each other or add a
  `shard.yml` with a target.
- Typing holds the summary cache: dropping one for a still-live map
  makes the next request re-infer everything it touches (a count-based
  eviction did this on every multi-view search). `VFS#@disk_revisions` keeps
  `{size, mtime_ns, revision}` across `@disk` LRU evictions so reloading an
  unchanged disk file reuses its revision without invalidating `Summaries`
  or `CallFacts`.
- **`Cooperative` checkpoints must raise (`Cooperative::Abort`), never
  `Fiber.yield`.** Suspending inside `Summaries`/`Infer` lets interleaved
  requests mutate shared `@stack` / `@scc_stack`; mid-SCC aborts unwind
  cleanly through `rollback_scc` so partial results never leak into
  `@cache`.
- **Keep `Types::Infer` transient and cache `Types::InferResult`.** Never
  store a live `Types::Infer` in long-lived caches or add process-global
  callbacks (`@@`) on `Infer` (multi-root workspaces run independent
  `Typing`/`VFS` instances). Cached body results go through
  `IDE::Typing#infer_at` / `#infer_body` (`Types::InferResult`); callers
  that need CFG replay (`env_before`, `binding_type_at`, `with_self_at`,
  `resolve_call`) use `IDE::Typing#infer_at_live`. Pass `source_loader` and
  `file_path` explicitly rather than via class variables or dummy `("", 1)`
  locations.
- **Pool `Syntax::Parser` and dispose transient `Syntax::Tree` instances.** Under
  `-Dcrystal_tree_sitter_no_init`, Boehm GC only sees the small Crystal wrapper
  (24 B / 112 B), not the native `libc malloc` parser (3–4.4 KB) or tree (up to
  tens of MB). Borrow parsers via `Syntax::Parser.borrow` / `.parse` /
  `.parse_ranges` (thread-safe and re-entrancy-safe across `Parallel`/`Isolated`
  contexts) instead of allocating ad-hoc `Syntax::Parser.new` or ephemeral
  `@parser` ivars, and use `Syntax::Parser.with_tree` / `.with_ranges` (or
  explicit `#dispose`) for every non-escaping transient tree. For `@[...]`
  annotation reflection, use `Syntax::AnnotationCache.get`. Inside
  `DefMapBuilder`, always collect pinned tree `object_id`s from committed
  `DefMap#constant_values` (`Macros.collect_node_trees`) before disposing
  transient expansion or `parse_ranges` trees so `NodeV`s stored in constant
  containers never dangle.
- **Cooperative `DefMapBuilder#build` yielding vs `ItemTree` mutation (#62).**
  `Index#update_with_changes` mutates `ItemTree`s in place (`ItemTree#move_to`
  and `DefMapBuilder.apply_tree_splice`), `make_builder` closures read/write
  unsynchronized `Index` state, and `Macros.guard_container` uses
  unsynchronized `@@walk_depth` / `@@walk_seen`. Keep `DefMapBuilder#build` on
  the cooperative LSP thread (yielding via `on_yield` → `LSP::Job.checkpoint` /
  `Cooperative.checkpoint_now` only at statement/expansion boundaries, never
  inside `guard_container`), guard concurrent builds of one `View` with
  `View#building`, and bump `Index#@tree_generation` on every edit/invalidation
  so paused builds discard partial state instead of reading shifted trees.
- **Selective `DefMap` cache invalidation.** `DefMap#declare_namespace` and
  `#add_include` skip full `@ancestors_cache`/`@path_cache`/`@subtypes_index`
  clears for unreferenced leaf types, but MUST still clear when an implicit
  intermediate namespace (`class A::B` before `class A`) receives its first
  real declaration (upgrading `Module` → `Class`/`Struct`/`Enum` adds an
  implicit superclass), when any newly created type's name matches a recorded
  reference or cached path segment, or when a leaf `add_include` matches a
  cached path segment (`Leaf::Nested`) or lookup scope. `add_extend` affects
  only metaclass lookups and does not invalidate `@ancestors_cache`,
  `@path_cache`, or `@subtypes_index`.
- `String#hash` / `Object#hash` are seeded per process: never persist
  them or compare them across processes (Phase 11 cache, compiler fact
  digests). Use `ClearLS::StableHash`.
- **Persistent cache.** Changing `Items::Item` (or any record in
  `items/item.cr`/`cond.cr`) needs the codec in `cache/pack.cr` updated;
  `spec/cache/pack_spec.cr` compares every ivar and fails if not. Bump
  `Cache::SCHEMA` for layout changes, and the patch version.
- **Persistent expansion packs (`PackKind::Expansions`, `SCHEMA >= 8`).**
  Never write `FileId`, `TypeId`, or `ExpansionStore` IDs to disk:
  `PersistedExpansionKey` and `PersistedSpanMap` use pack-relative paths,
  with `nil` path encoding `DefMapBuilder::VIRTUAL_FILE_ID`. Only persist
  depth-0 successful expansions whose `HostRead` log is empty or
  `FlagRead`/`VersionRead`-only (never `PathRead` or `TypeMetaRead`) and
  whose non-virtual paths all lie inside the same stdlib or shard pack root.
- **Compile-time constant container mutations.** Key `DefMap#constant_values`
  by `{declaring_type_id, name}` via `DefMap#lookup_constant_site` (never by
  lookup scope, so inherited accumulators share the declaring owner while
  redeclared subclass constants stay isolated). Stage working copies on
  `DeclHost` and commit atomically before `walk_scope` and before the
  `body.strip.empty?` early returns in `process_inline_macro` and
  `expand_hook`. Resolve the active `DeclHost` from `interp.host` inside
  `DeclTypeRef#call` so stored `TypeNodeV`s log reads on the running
  expansion, exclude mutating expansions from `ExpansionCache` and
  `try_update_in_place`, and keep expression-macro mutations local via
  `MacroTypeRef` (`ConstantStager`) and `TypeTable#raw_union` so macro-level
  unions do not ancestor-merge.
- **Composite `DeclTypeRef` / `UnionTypeRef` cache soundness.** `TypeMetaRead`
  is keyed only by base `(type_name, metaclass, query, arg)`, never by generic
  arguments. Pure queries on instantiated `DeclTypeRef` (`@type_args != nil`,
  such as `name` and `type_vars`) and `type_vars` on metaclasses must **not**
  emit `TypeMetaRead`s (they are already covered by the `PathRead` or constant
  `value_digest` that produced the ref); emitting a base-keyed `TypeMetaRead`
  causes spurious cache misses in `DeclHost.validate_reads?`. Also check
  `uninstantiated_named?` in `IDE::MacroTypeRef` because `MacroTypeRef.normalize`
  populates `TypeParam`s on bare generics (`Array` → `Array(T)`).
- **Macro-expression call arguments (`{{ ... }}`) and `Union#types` `Nil`.**
  `{{ ... }}` in a macro call argument (e.g. `Habitat.track({{ @type }})`)
  evaluates in the caller's scope (`caller_host`), not the receiver macro's
  `eval_scope`; when `eval_scope != ns`, key `ExpansionCache` by
  `"#{eval_scope}@#{ns}"` so two callers do not alias each other's cache entry.
  Synthetic `Nil` nodes emitted by `Union#types` (`nilable_type?` /
  `nilable_constant?`) must return `["Nil"]`, `"Nil"`, and `global? = true`
  in `Path` macro methods instead of splitting the underlying type name.
- **Dangling `.` / `::` before keywords during completion.** `tree-sitter-crystal`
  parses `obj.\nend` and `obj.\nif` as `.end` / `.if` calls (often with
  `has_error? == false`), unbalancing outer blocks and dropping downstream
  defs. `Index#try_dangling_member_cutoff` masks dangling EOL `.` → `' '` and
  `::` → `"  "` (identical byte length, zero offset shift), skips string,
  comment, and macro CST nodes, and validates `reflected_def_bodies_changed?`
  against raw `state.text`.
- **Cached `TypeTable#generic_bindings`.** `generic_bindings` and
  `generic_bindings_for` return cached hashes; callers extending the map (such
  as `Infer#method_groups_all` binding `"R"` for `Proc`) must `.dup` before
  mutating.
- **`CompilerFacts.filter_source_defs` guardrails.** Never drop a method
  fact when its file's `ItemTree` had parse recovery (`tree.recovered`) or
  when the fact's byte offset falls inside any `MacroCall` (including
  `block_range`) or `InlineMacro` range — those facts must reach `apply` for
  full `declared?` and `attached_facts` matching.
- Specs that reuse a project directory must not rewrite unchanged files:
  the local cache validates by mtime (`FeatureClient` writes only
  changed files).
- `soak.py`/`sweep.py` measure a cold server: `lsp_client.py` turns the
  warm-up off unless the script asks (`warm.py`); pass `--no-cache` with
  `CLEAR_LS_ARGS` to measure parsing.
- Don't keep `Infer` objects for many bodies (~100 KB each): keep
  `Typing#call_facts` or summaries (the warm-up's 772 MB lesson).
- **LSP JSON: omit optional fields, never send `null`.** Neovim's
  built-in completion indexes `item.textEdit` and fails on
  `vim.NIL`. Build optional fields conditionally
  (`completion_item_json`).
- **Settings:** add keys to `Settings::KEYS` and regenerate
  `docs/settings.md` (`bin/clear-ls settings-doc`); the spec fails
  otherwise. Rebuild `bin/clear-ls` first: the spec compares against
  the source, the command prints from the binary.
- **Setters are `name=` calls with no HIR argument**: the value is the
  parent assignment's (`Infer#setter_value`). Code that looks for `name=`
  by word must search `name` (`References.setter?`).
- **`Item#detail` is a type only for written declarations**: `@x = v` in a
  type body, accessor defaults, and record defaults store the value text
  (`initializer?` marks all value-text details). Check it before showing
  `detail` as a type (`TypeInfo#declared_text`); a value like
  `make_widget` printed as `@x : make_widget` reads as an answer.
- **`Node#parent` is O(depth)** (Tree-sitter walks down from the root).
  Per-node ancestor walks inside a whole-file walk are quadratic; keep a
  scope stack during the walk instead (`SemanticTokens#tokens`).
- `VFS#id_for` costs ~9 µs (URI normalisation): cache it in loops.
- The real compiler rejects some fixtures that the fake spec prelude
  accepts (a class named `Box` collides with stdlib `Box(T)`).
- **Stdlib facts (Phase 20).** `require` takes no absolute path: the
  stdlib program requires by name, with `CRYSTAL_PATH` set to the stdlib
  in a temp directory (a project `lib/json` would shadow `json`). Crystal
  types ivars with the same guessing rules clear-ls copies: a fact only
  helps where the copy is weaker. The compiler locates defs in a
  `{% begin %}` at its `{%`, enum predicates at the member's name, and
  lists inherited ivars on every subclass and `lib` funs as both
  instance and class methods. Facts of an operator have no body: with
  an unknown argument every overload fits (`Infer#builtin_return`).
- `contain "a : Int32"` also matches `a : Int32 | Float64`: end type
  assertions on hovers with `\n`.
- `FeatureClient` defaults to `compiler: {enabled: false}`. `request` waits
  for deferred responses, and `cleanup` sends `shutdown`, which removes the
  exporter temp file.

## macOS

- **Endpoint agents tax `open()`.** On the M3 Pro used for Phase 15
  (endpoint agent installed), `open()` from a freshly built binary costs
  ~110 µs (~15 µs from Python on the same paths) and doesn't get faster
  beyond 2 threads; `stat` and `readdir` stay cheap. The first launch of
  a new binary is ~0.5 s slower. Compare builds interleaved (A, B, A,
  B), never a first run against a warm one, and avoid opening unchanged
  files and directories (the walk and global-layer caches).
- **Memory is the physical footprint, not RSS.** macOS RSS counts
  freed malloc regions the kernel reclaims under pressure (Marten after
  indexing: 153 MB RSS, 103 MB footprint). `lsp_client.py` reports
  `footprint -p` there; `malloc_zone_pressure_relief` (a `malloc_trim`
  equivalent) freed nothing measurable.
- **`/var` and `/tmp` are symlinks** to `/private/...`, and `$TMPDIR`
  ends in `/` (`"$TMPDIR/x"` has `//`). The compiler reports real paths
  (or the given ones, depending on how it was invoked), Neovim names
  buffers by real path but keeps a folder's given path. Compare paths
  through `VFS#canonical_uri`; specs that compare compiler paths use
  `File.realpath` of their temp dir.
- **Don't `Path#normalize` paths.** Homebrew's `CRYSTAL_PATH` is
  `.../crystal/1.22.2/bin/../share/crystal/src`: every stdlib path
  contains `..`, and normalising it in one place (it was tried in
  `VFS.path_for`) splits file identities: references 3× slower, warm-up
  3× longer. `path_for` only collapses `//`.
- **Homebrew ships a shared `libtree-sitter`** (0.27): an ad-hoc build
  without `PKG_CONFIG_PATH=build/pkgconfig` links it silently instead
  of the vendored static 0.26.9. `make verify-static` checks `otool -L`.
- Mach-O symbols start with `_` (`_tree_sitter_crystal`); GNU
  `timeout`, `ldd` and `/proc` don't exist (`tools/` falls back).
- **Release binaries and `make`:** `$(BIN)` used to depend on the phony
  `deps`, so `make spec` and `make verify-static` rebuilt
  `bin/clear-ls` as a debug build even right after `make release` (a
  3× "regression" in a timing). Fixed in Phase 15; still, `make spec`
  rebuilds it (debug) whenever sources changed: run `make release` last
  before timing.
- **mtime shortcuts and coarse timestamps** (Linux too): files written
  back to back often share one mtime (93 of 100 on ext4 on the EPYC),
  so specs that rely on two copies having different mtimes must set
  them (`File.touch(path, time)`). The caches trust size + mtime (and a
  directory's mtime for its listing), like `make` and git's index: a
  same-size edit within one timestamp tick of the cached stat is
  missed until the file changes again.
- **Flaky compiler specs (open):** twice in ~10 full runs a
  multi-folder spec that runs the real compiler failed (`checks each
  folder's programs in its own directory`, `keeps compiler facts in
  the index of the entry's root`); 2 of 25 repeated runs once, then 0 of
  140 (with and without debug logs). Not explained yet.
