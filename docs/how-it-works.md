# How it works

```text
VFS (disk + unsaved buffers) → snapshot → Tree-sitter CST (incremental)
   ├── declarations → ItemTree → DefMapBuilder (program-order macro expansion) → DefMap (+ residual compiler facts) → Index
   └── bodies (on demand) → HIR → CFG → flow-sensitive inference → overload resolution
                                              ↑ per-call return summaries & value-macro evaluation
crystal build / tool (background) → diagnostics, residual compiler facts, expandMacro, formatting
```

- **Two trees.** Declarations (classes, methods, constants) and method bodies
  are separate representations. `DefMapBuilder` walks each program in Crystal
  program order (`prelude` → roots → `require` at statement order), merging
  reopened types and expanding declaration macros, inline declaration macros,
  and hooks (`inherited`, `included`, `extended`, `method_added`, `finished`)
  into a `DefMap` that does lookups the way the compiler does. Bodies are
  lowered on demand and cached per file revision. Editing a method body —
  including inside a pure DSL macro block whose structural declarations did
  not change — does not rebuild the declaration index.
- **Inference.** Each body becomes a control-flow graph. A dataflow solver
  computes the type of every local at every point, narrowing at each branch.
  Calls are resolved against all overloads with three-valued matching
  (yes / no / maybe), so unknown arguments never rule out an overload.
  Return types of unannotated methods are computed per call shape, with
  budgets that keep requests responsive. Macro calls used as values are
  evaluated lazily on demand during inference.
- **Program views.** Each program (a shard target, a spec suite, a script)
  gets its own `DefMap` built from its own `require` closure, so a file sees
  the same declarations the compiler would see. Depth-0 declaration
  expansions are cached in memory across rebuilds and persisted in global
  stdlib and shard expansion packs across restarts.
- **Residual compiler facts fill gaps.** After each background check, an
  exporter collects what owned macro expansion cannot determine: undeclared
  instance variable types (`@x = expr`, `out @x`), macro-generated def bodies
  that still contain type-dependent macro syntax (`@def`,
  `@type.instance_vars`, `typeof`, e.g. `JSON::Serializable`), external/`run`/
  ECR or fail-closed declaration macros, and unemitted overloads. These are
  added only where source and expanded declarations lack them, labeled as
  coming from the compiler, and dropped for files saved since the check.
  Remaining stdlib gap methods (`Int32#+`, `Enum#to_i8`, etc.) come from one
  stdlib-only export, cached globally.
- **Static Tree-sitter.** The Tree-sitter runtime and Crystal grammar are
  compiled from pinned sources and linked into the binary. There's no
  dynamic dependency to install.

The code is organized in layers under `src/clear_ls/`: `base`, `syntax`,
`macros`, `vfs`, `items`, `cache`, `semantics`, `workspace`, `hir`, `flow`,
`types`, `compiler`, `ide` and `lsp`. Each layer depends only on the layers
below it, and only `syntax/` uses Tree-sitter directly. The `ide` layer has
no protocol types, and `lsp` maps it to JSON-RPC.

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

