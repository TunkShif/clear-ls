# Status

> Archived 2026-11-21: development tracking moved to [GitHub issues](https://github.com/TunkShif/clear-ls/issues). Kept for history; not updated.


Where development stands; update at every phase boundary (and when work
stops mid-phase). History and per-phase details are in
[roadmap.md](roadmap.md).

- **Done:** Phases 0–24 (last: macro calls of the enclosing type
  resolve in a type body; a return annotation is a restriction, so the
  body type wins when it is narrower; hover no longer claims a built-in
  for an unmatched member, 0.23.2; review fixes in 0.23.3: generic
  bindings on a narrowed body type, the annotation kept when a subclass
  overrides the def, the nearer of a def and a macro answers a
  type-body call; verified on macOS, Linux not rerun;
  [roadmap.md](roadmap.md#phase-24--macro-calls-in-type-bodies-return-annotations));
  before that, Phase 23: `self.new` typed by its body,
  constructors of a type from `self.new` and `initialize` in inference,
  completion, hover, signature help and definition, inlay hints on ivar
  declarations, macro hover, generated-by notes, 0.23.0; verified on
  Linux, macOS skipped this round;
  [roadmap.md](roadmap.md#phase-23--constructors-accessor-hints-macro-hover-done));
  before that, constant hover with type and value,
  compiler-defined constants, owner type params from class-method
  calls, named args to `@ivar` params, doc directives, 0.22.0;
  before that, `{% if %}` branches as code, 0.21.0:
  hover, definition, completion, references and locals inside plain
  branches of method bodies and declarations, inactive ones included;
  the target's branch flows on; before that, macro-generated members
  and stdlib compiler facts, 0.20.0: one cached stdlib export (`Enum#to_i8`,
  numeric operators, `HTTP::Client.get`, `Log.info`), overloads from
  one macro location, ivar facts for every type, enum predicates as
  items, `forward_missing_to` resolved from source; verified on Linux
  and macOS; before that, clear-ls's own tree-sitter-crystal,
  branch `clear-ls` of the fork, pinned by commit: `self`
  fun params, `&.x = v`, keyword accessor names, `#<` in regex, splats in
  literals, `.[i]` continuation lines, unnamed proc fun params, `_`
  arguments, `&.pos[i]?`, trailing commas after parenless calls, `}}` in
  macro content, comments before named tuple entries; stdlib 1645/1646,
  Marten + Athena 2068/2068; before that, C bindings: `lib_c/<target>` require
  path, funs/globals/fields navigate like methods, declaration hover,
  compiler pseudo-method docs and `Pointer(Void)`; before that, annotations: completion inside `@[`
  and its arguments, hover on built-in annotations and arguments,
  aliases inside type paths; before that, type definition from inferred types,
  declaration, range formatting from the formatter's hunks; before that,
  macOS: every tool, spec and Neovim
  check runs unchanged on Linux and macOS, folders and documents named
  through symlinks or with `//`, directory listings and unchanged
  stdlib/shard files taken from the cache by mtime, concurrent compiler
  detection; Marten warm start on an M3 Pro 280–363 → 174–237 ms, on
  Linux 235–254 → 209–239 ms; before that, multi-root workspaces: one index per
  workspace folder sharing stdlib/shard trees, each program compiled in
  its project's directory, folders added/removed live; before that,
  snippets and require completion:
  `do ... end` with block parameters, exhaustive `case` branches,
  opt-in definition/control-flow snippets gated by where the compiler
  accepts them, require path completion for local files, stdlib and
  direct shards; before that, editing UX: accessor symbols for
  references/rename, setter/operator/block completion, alias names in
  hints, block form code action, one settings schema; before that,
  startup and warm caches: a two-layer
  persistent index cache, warm start on Marten ~240 ms, compiler facts
  from the last session, a background warm-up that makes the first
  references search warm; before that, responsiveness: long requests are
  cancellable jobs with budgets, specs share one program view, freed
  parser memory is returned; before that, workspace identity:
  references, rename, incoming calls, type hierarchy and quick fixes by
  resolved identity; earlier: every Crystal book
  example matches the compiler or is a recorded deviation,
  [book-gaps.md](../dev/book-gaps.md)), plus the post-Phase-8 usage-feedback
  fixes C1–C4, C7 ([roadmap.md](roadmap.md#usage-feedback-after-phase-8-done)).
- **Also done:** fix round after Phase 10 — top-level `include` and the
  file-body namespace ([roadmap.md](roadmap.md#fix-round-after-phase-10-top-level-include-done)).
- **Also done:** fix round after Phase 18 — bodies keyed by range (a
  file starting with `def` mixed up its file body and that def)
  ([roadmap.md](roadmap.md#fix-round-after-phase-18-bodies-keyed-by-range-done)).
- **Also done:** fix round during Phase 19 — type hover takes the doc
  from the first declaration that has one (`File`)
  ([roadmap.md](roadmap.md#fix-round-during-phase-19-type-doc-from-a-reopening-done)).
- **Also done:** fix round during Phase 19 — no inlay hint where the
  type is written (`->(x : T)`, `uninitialized T`, `.as(T)`)
  ([roadmap.md](roadmap.md#fix-round-during-phase-19-no-hint-where-the-type-is-written-done)).
- **Also done:** fix round during Phase 19 — return type hint of
  `def foo()` after the parens, not before them
  ([roadmap.md](roadmap.md#fix-round-during-phase-19-return-type-hint-after-empty-parens-done)).
- **Also done:** hover/definition/highlight/tokens on type parameters
  and `forall` variables
  ([roadmap.md](roadmap.md#hover-and-definition-on-type-parameters-done)).
- **Also done:** fix round after Phase 21 — `lib` typedefs act as
  subtypes of their target: `ptr.null?` on `type IconvT = Void*`,
  `s + 1` on `type SemT = Int` (0.21.1;
  [roadmap.md](roadmap.md#fix-round-after-phase-21-lib-typedefs-use-their-targets-members-done)).
- **Also done:** declarations in `{% begin %}` and macro-split
  signatures: `File.read`/`write`/`new`, `spawn`, `Socket.tcp` have
  items, and their calls are typed with the def's file open or closed
  (0.19.1, 0.19.3;
  [roadmap.md](roadmap.md#declarations-in--begin--and-macro-split-signatures-done)).
- **Next:** no phase planned. Candidate: a fix round for blocks on a
  union receiver (open threads below). Phase 23 was not run on macOS;
  do it with the next phase's verification.
- **Branch:** `dev/next` (Phase 19–23 work after the earlier phases were
  merged into `main`), not merged into `main`. The grammar is the fork
  `TunkShif/tree-sitter-crystal` (`main` at `32319fe`, the Phase 19
  commits consolidated); `GRAMMAR_REPO`/`GRAMMAR_REV` pin it (0.19.4).
  Crystal code follows `crystal tool format` (`make format-check`).

## Resume

```sh
git log --oneline | head -3
tools/external.sh             # Marten for soak.py / sweep.py
crystal --version             # 1.22.x
make && make spec             # all green
make verify-static
make release && make nvim-check
python3 tools/warm.py         # Phase 11 criteria on Marten
bin/clear-ls settings-doc > docs/settings.md   # after changing settings.cr
```

Then read [architecture.md](../dev/architecture.md) for the code map and
[gotchas.md](../dev/gotchas.md) before touching an area.

## Open threads

Known gaps relevant to the next phases (full lists under each phase in the
roadmap and in [architecture.md](../dev/architecture.md#known-limitations)):

- Phase 24 gap: a macro-generated getter keeps its annotated return
  type, so `config.dian.` completes only the annotated base class
  (`Marten`'s `namespace` macro returns `Marten::Conf::Settings` while
  the body's ivar is the project's subclass). The ivar fact is there;
  refining it is a heuristic, not taken. Unannotated defs take the
  matched body only, without the receiver's subclass overrides
  ([architecture.md](../dev/architecture.md#known-limitations)). The
  `compiler` Neovim check shows a bare `@label` before the check on
  macOS (README expects `@label : String`); seen with 0.23.2 too.
- Phase 23 gaps: a class-level `@e = E.new(1)` with a custom
  `self.new` is unknown (ivar initializers get no call inference); a
  compiler-fact def without a written return type has no type at its
  call (`b = foo.hooked(1)`).
- A block on a union receiver takes the block arguments of the union's
  first member (found in Phase 22 step 1; Marten `template/context.cr`,
  `v` changes between runs with the union order).
- Language parity: `tools/book_diff.py` must stay free of mismatches;
  new deviations need a `# cls:` marker and a book-gaps.md entry.
- Diagnostics describe saved files only (compiler limitation).
- Multi-root: references and rename stay in one project's index (see
  [architecture.md](../dev/architecture.md#known-limitations)). Requires are
  resolved on every start; cached
  compiler facts may be stale until the first check (see
  [architecture.md](../dev/architecture.md#known-limitations)).
