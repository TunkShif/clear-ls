# clear-ls

A fast, error-tolerant language server for [Crystal](https://crystal-lang.org),
written in Crystal.

clear-ls gives you completion, hover types, go-to-definition, references,
rename, inlay hints and more while you type, including in unsaved files and
in code that doesn't parse yet. It doesn't wait for the compiler.

## The idea

Crystal's compiler only answers questions about a program once the whole
program compiles. That's too slow and too strict for an editor, where the code
is half-written most of the time. clear-ls answers interactive requests from
its own error-tolerant semantic model — including program-order declaration
macro expansion and lazy value-position macro evaluation — and keeps the real
`crystal` compiler in the background for diagnostics, formatting, macro
expansion preview, and residual compiler facts (undeclared instance variable
types, type-dependent def-body macros, and external or fail-closed macros).

When clear-ls can't work out a type, it says the type is unknown rather than
guessing from names. Wrong answers do more damage than missing ones.

## Features

| Area | What you get |
|---|---|
| Navigation | Go to definition, references, implementation, type definition, call/type hierarchy, document/workspace symbols |
| Types & hover | Inferred local and return types, overload signatures, docs with `crystal docs` rules, macro and generated-by info |
| Inlay hints | Types of locals, block parameters, return types and untyped ivars |
| Signature help | Overloads matching the arguments so far, including `Foo.new(` |
| Completion | Members, paths, constants, ivars, keywords, snippets, `require` paths, exhaustive `case` |
| Refactoring & code actions | Rename by identity, quick fixes from diagnostics, `{ }` ↔ `do end` rewrite |
| Compiler integration | Diagnostics from `crystal build`, formatting, `crystal tool expand` preview, residual compiler facts (undeclared ivars, def-body macros, fallback generated members) |
| Language coverage | Flow narrowing, generics, splats, declaration macros & hooks, value-position macros, `{% if %}` branches, C bindings, `forward_missing_to` |
| Workspaces & performance | Multi-root, per-program views, ~200 ms warm start on large projects |

Full list: [docs/features.md](docs/features.md).

## Installation

Prebuilt binaries are attached to each [GitHub release](https://github.com/TunkShif/clear-ls/releases)
for Linux (x86_64 and ARM64) and macOS (Apple Silicon):

```sh
# e.g. for macOS on Apple Silicon
tar -xzf clear-ls-*-aarch64-apple-darwin.tar.gz
ln -sf "$PWD/clear-ls" ~/.local/bin/clear-ls
```

Each archive contains the `clear-ls` binary and a short README, with a
`.sha256` checksum file alongside it.

To build from source instead:

**Requirements:** Crystal ≥ 1.22, a C compiler, `git` and `make`. Linux and
macOS are supported; Windows is untested ([#16](https://github.com/TunkShif/clear-ls/issues/16)).

```sh
git clone https://github.com/TunkShif/clear-ls.git
cd clear-ls
make release
```

This fetches pinned versions of the Tree-sitter runtime and clear-ls's own
`tree-sitter-crystal` grammar (`GRAMMAR_REPO`/`GRAMMAR_REV` in the Makefile:
the fork `TunkShif/tree-sitter-crystal`), builds them as static
libraries, and builds an optimized `bin/clear-ls`. Building needs a C
compiler, not Node or the tree-sitter CLI. Put the binary on your `PATH`:

```sh
ln -s "$PWD/bin/clear-ls" ~/.local/bin/clear-ls
clear-ls version
```

At runtime, clear-ls needs the `crystal` executable. It reads `CRYSTAL_PATH`,
the compiler version and the target from `crystal env`. To use a different
executable, set `CRYSTAL=/path/to/crystal` or the `compiler.path` setting.

## Recommended setup

List your programs as `targets` in `shard.yml`, so clear-ls knows which
programs the project has:

```yaml
targets:
  server:
    main: src/server.cr
  manage:
    main: manage.cr
```

Without them it falls back to everything under `src/` (see
[docs/usage.md](docs/usage.md)).

For Neovim 0.11+, create `~/.config/nvim/lsp/clear_ls.lua`:

```lua
return {
  cmd = { "clear-ls", "lsp" }, -- add "--log-file", "/tmp/clear-ls.log" to debug
  filetypes = { "crystal" },
  root_markers = { "shard.yml", ".git" },
  init_options = {
    completion = { blockStyle = "braces" }, -- or "do"
  },
}
```

Then enable it in `init.lua`, along with inlay hints, which Neovim turns off
by default:

```lua
vim.lsp.enable("clear_ls")
vim.lsp.inlay_hint.enable(true)
```

More options, completion plugins, multi-project setup and macro expansion:
[docs/editors.md](docs/editors.md). Commands and configuration:
[docs/usage.md](docs/usage.md).

## Editor support

| Editor | Status |
|---|---|
| Neovim 0.11+ | Supported — [docs/editors.md](docs/editors.md#neovim) |
| VS Code | Planned — [#14](https://github.com/TunkShif/clear-ls/issues/14) |
| Zed | Planned — [#15](https://github.com/TunkShif/clear-ls/issues/15) |
| Other LSP clients | Any stdio client — [docs/editors.md](docs/editors.md#other-editors) |

## Documentation

- [Features](docs/features.md)
- [Usage](docs/usage.md)
- [Editors](docs/editors.md)
- [Known limitations](docs/limitations.md)
- [How it works](docs/how-it-works.md)
- [Settings](docs/settings.md)

For contributors:

- [Architecture](docs/dev/architecture.md)
- [Development](docs/dev/development.md)
- [Gotchas](docs/dev/gotchas.md)
- [Design documents](docs/dev/design/)
- [Book gaps](docs/dev/book-gaps.md)
- [Tree-sitter grammar notes](docs/dev/tree-sitter-grammar-notes.md)

## Development

```sh
make            # debug build of bin/clear-ls
make spec       # run the specs
make verify-static
make nvim-check # headless Neovim checks against tools/fixtures/
```

See [docs/dev/development.md](docs/dev/development.md) for the workflow and
[docs/dev/gotchas.md](docs/dev/gotchas.md) before you change an area. The
scripts in `tools/` are described in [tools/README.md](tools/README.md).

## License

[MIT](LICENSE)
