# opal

> **Note:** This project was formerly known as `clear-ls` (repository: `opal-ls`). Older issues, release tags, and archived notes may still refer to `clear-ls`.

An error-tolerant semantic front-end and language server for
[Crystal](https://crystal-lang.org), written in Crystal.

Designed as an independent IDE front-end (similar in spirit to
`rust-analyzer`), opal implements its own incremental analysis pipeline —
Tree-sitter parsing, HIR lowering, CFG-based flow-sensitive type inference,
and macro evaluation — to deliver completion, hover types, go-to-definition,
references, rename, and inlay hints while you type, even in unsaved or
broken files.

## Status & roadmap

opal is under active pre-release development on Linux and macOS. Most core LSP
features are ready for daily use today in Neovim 0.11+ and other stdio LSP
clients, including on macro-heavy Crystal web frameworks (such as Marten and
Lucky). Remaining work before the first public release focuses on edge-case
fixes, feature completeness, and internal architecture refactoring:

| Area | Status | Direction |
|---|---|---|
| Semantic soundness & bugfixes | In progress | Close remaining type-inference, generic substitution, and file-private scoping edge cases |
| Compiler-free analysis & diagnostics | Planned | Bring macro expansion and inference to parity for responsive native diagnostics and macro previews without `crystal build` |
| IDE ergonomics & DSL support | In progress | Static code actions, hover/inlay/completion polish, call-site awareness for untyped defs, macro/DSL completions, per-project settings, and cross-project navigation |
| Reusable core & web showcase | Planned | Extract a protocol-free semantic/IDE layer, target WebAssembly, and ship an interactive browser playground |
| Editor integrations & packaging | Planned | Finalize `opal-ls` release packaging alongside first-class Zed and VS Code support |

See the issue tracker for current progress.

## The idea

Because Crystal performs whole-program compilation, the compiler cannot provide
semantic information for incomplete or non-compiling code. opal addresses this
with an independent, error-tolerant semantic front-end designed for interactive
editing.

Requests are answered directly from opal's own pipeline — program-order
declaration macro expansion, lazy value- and `def`-body macro evaluation,
HIR/CFG dataflow analysis, and per-call-shape method summaries. Type inference
is conservative: values whose types cannot be determined from available
evidence remain unknown rather than using name-based heuristics.

The release goal is to provide native syntax/semantic diagnostics and macro
expansion previews without invoking `crystal build`, and to expose the
protocol-free semantic core for standalone tooling and WebAssembly targets.
Currently, `crystal` is still invoked in the background as a transitional layer
for diagnostics, formatting, `crystal tool expand`, and residual compiler facts
while native parity is completed.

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

Prebuilt binaries are attached to each [GitHub release](https://github.com/TunkShif/opal-ls/releases)
for Linux (x86_64 and ARM64) and macOS (Apple Silicon):

```sh
# e.g. for macOS on Apple Silicon
tar -xzf opal-*-aarch64-apple-darwin.tar.gz
ln -sf "$PWD/opal" ~/.local/bin/opal
```

Each archive contains the `opal` binary and a short README, with a
`.sha256` checksum file alongside it.

To build from source instead:

**Requirements:** Crystal ≥ 1.22, a C compiler, `git` and `make`. Linux and
macOS are supported; Windows is untested ([#16](https://github.com/TunkShif/opal-ls/issues/16)).

```sh
git clone https://github.com/TunkShif/opal-ls.git
cd opal-ls
make release
```

This fetches pinned versions of the Tree-sitter runtime and opal's own
`tree-sitter-crystal` grammar (`GRAMMAR_REPO`/`GRAMMAR_REV` in the Makefile:
the fork `TunkShif/tree-sitter-crystal`), builds them as static
libraries, and builds an optimized `bin/opal`. Building needs a C
compiler, not Node or the tree-sitter CLI. Put the binary on your `PATH`:

```sh
ln -s "$PWD/bin/opal" ~/.local/bin/opal
opal version
```

At runtime, opal needs the `crystal` executable. It reads `CRYSTAL_PATH`,
the compiler version and the target from `crystal env`. To use a different
executable, set `CRYSTAL=/path/to/crystal` or the `compiler.path` setting.

## Recommended setup

List your programs as `targets` in `shard.yml`, so opal knows which
programs the project has:

```yaml
targets:
  server:
    main: src/server.cr
  manage:
    main: manage.cr
```

Without `targets`, library shards fall back to conventional `src/<name>.cr`
(matching `shard.yml`'s `name`, as generated by `crystal init lib`); otherwise
opal warns and runs compiler checks per-file (see
[docs/usage.md](docs/usage.md)).

For Neovim 0.11+, create `~/.config/nvim/lsp/opal.lua`:

```lua
return {
  cmd = { "opal", "lsp" }, -- add "--log-file", "/tmp/opal.log" to debug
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
vim.lsp.enable("opal")
vim.lsp.inlay_hint.enable(true)
```

More options, completion plugins, multi-project setup and macro expansion:
[docs/editors.md](docs/editors.md). Commands and configuration:
[docs/usage.md](docs/usage.md).

## Editor support

| Editor | Status |
|---|---|
| Neovim 0.11+ | Supported — [docs/editors.md](docs/editors.md#neovim) |
| VS Code | Planned — [#14](https://github.com/TunkShif/opal-ls/issues/14) |
| Zed | Planned — [#15](https://github.com/TunkShif/opal-ls/issues/15) |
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
make            # debug build of bin/opal
make spec       # run the specs
make verify-static
make lsp-check  # Python stdio LSP feature suite (tools/lsp_suite/)
make nvim-check # headless Neovim real-editor E2E checks (tools/nvim/)
```

See [docs/dev/development.md](docs/dev/development.md) for the workflow and
[docs/dev/gotchas.md](docs/dev/gotchas.md) before you change an area. The
scripts in `tools/` are described in [tools/README.md](tools/README.md).

## Credits & inspirations

- [Crystal](https://github.com/crystal-lang/crystal) — the Crystal compiler, language reference, and standard library.
- [rust-analyzer](https://github.com/rust-lang/rust-analyzer) — primary architectural inspiration for an independent, error-tolerant IDE front-end.
- [Solargraph](https://github.com/castwide/solargraph) — early inspiration for declaration indexing, scoping, and static analysis for Ruby-family syntax.
- [Crystalline](https://github.com/elbywan/crystalline) — pioneering Crystal LSP and inspiration for source-first indexing paired with compiler semantics.
- [Marmennill](https://github.com/marmenlind/marmennill) & [marmennill-lsp-bench](https://github.com/marmenlind/marmennill-lsp-bench) — Crystal LSP and protocol audit / benchmarking methodology.
- [Microlite](https://github.com/nobodywasishere/microlite) & [lsp-conformance](https://github.com/nobodywasishere/lsp-conformance) — Crystal LSP and inline-annotated 42-method LSP conformance suite.
- [Ameba](https://github.com/crystal-ameba/ameba) — static code analysis for Crystal.
- [Mint](https://github.com/mint-lang/mint) — compiler and language tooling written in Crystal.
- [Tree-sitter](https://github.com/tree-sitter/tree-sitter), [tree-sitter-crystal](https://github.com/crystal-lang-tools/tree-sitter-crystal), and [crystal-tree-sitter](https://github.com/crystal-lang-tools/crystal-tree-sitter) — incremental parsing runtime, upstream Crystal grammar, and Crystal bindings.
- [Wavellite](https://github.com/sol-vin/wavellite) & [Lapis](https://github.com/sol-vin/lapis) — Crystal-to-WebAssembly inspiration and idiomatic Crystal stdlib, C ABI, AST-rewriting macro, and nested DSL test patterns.
- [Marten](https://github.com/martenframework/marten), [Lucky](https://github.com/luckyframework/lucky), and [Avram](https://github.com/luckyframework/avram) — real-world Crystal web/ORM frameworks used for macro expansion test cases and large-project benchmarks.

## License

[MIT](LICENSE)
