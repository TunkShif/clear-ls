# How it works

```text
VFS (disk + unsaved buffers) → snapshot → Tree-sitter CST (incremental)
   ├── declarations → ItemTree → DefMap (+ compiler facts) → Index
   └── bodies (on demand) → HIR → CFG → flow-sensitive inference → overload resolution
                                              ↑ per-call return summaries
crystal build / tool (background) → diagnostics, macro facts, expansions, formatting
```

- **Two trees.** Declarations (classes, methods, constants) and method bodies
  are separate representations. Declarations are merged across reopened types
  into a `DefMap` that does lookups the way the compiler does. Bodies are
  lowered on demand and cached per file revision. Editing a method body
  doesn't rebuild the declaration index.
- **Inference.** Each body becomes a control-flow graph. A dataflow solver
  computes the type of every local at every point, narrowing at each branch.
  Calls are resolved against all overloads with three-valued matching
  (yes / no / maybe), so unknown arguments never rule out an overload.
  Return types of unannotated methods are computed per call shape, with
  budgets that keep requests responsive.
- **Program views.** Each program (a shard target, a spec suite, a script)
  gets its own `DefMap` built from its own `require` closure, so a file sees
  the same declarations the compiler would see.
- **Compiler facts fill gaps.** After each background check, an exporter
  collects methods and instance variables that macros generated. These are
  added only where the source has no declaration, labeled as coming from the
  compiler, and dropped for files saved since the check. A method fact also
  carries the body the compiler materialised (`m.body` after
  `macro finished`), so inference types a generated method from the code the
  compiler typed instead of guessing. The stdlib's macro-generated methods
  come from one stdlib-only export, cached globally.
- **Static Tree-sitter.** The Tree-sitter runtime and Crystal grammar are
  compiled from pinned sources and linked into the binary. There's no
  dynamic dependency to install.

The code is organized in layers under `src/clear_ls/`: `syntax`, `vfs`,
`items`, `cache`, `semantics`, `workspace`, `hir`, `flow`, `types`,
`compiler`, `ide` and `lsp`. Each layer depends only on the layers below it,
and only `syntax/` uses Tree-sitter directly. The `ide` layer has no protocol
types, and `lsp` maps it to JSON-RPC.

## Further reading

- [Architecture](dev/architecture.md): the code map, design decisions and
  internals by area.
- [Semantic architecture](dev/design/crystal-lsp-semantic-architecture.md):
  the design behind the CST/HIR split, DefMap, CFG, inference and overloads.
- [Cursor position lookup](dev/design/cursor-position-semantic-lookup.md):
  how a cursor position is mapped to semantic data.
- [Persistent cache](dev/design/persistent-cache.md): cache layers,
  invalidation and file format.
- [Book gaps](dev/book-gaps.md): known differences from the language
  reference.
- [Tree-sitter grammar notes](dev/tree-sitter-grammar-notes.md): changing
  clear-ls's grammar, coverage and known parse gaps.
- [Settings](settings.md), [Roadmap](archive/roadmap.md),
  [Status](archive/status.md).

