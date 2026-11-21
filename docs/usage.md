# Usage

Your editor starts the server on stdio:

```sh
clear-ls lsp [--log-level debug] [--log-file PATH] [--no-cache]
```

Other commands:

| Command | |
|---|---|
| `clear-ls version` | Version, build ID and grammar ABI |
| `clear-ls cache info [ROOT]` | Locations and sizes of the persistent cache |
| `clear-ls cache clear [ROOT]` | Delete a project's cache and the global packs it uses |
| `clear-ls settings-doc` | Print the settings reference |
| `clear-ls dump-cst FILE` / `dump-items FILE` | Print the syntax tree or the declarations of a file |
| `clear-ls dump-hir FILE LINE` / `dump-cfg FILE LINE` | Print the body IR or control-flow graph of the `def` at LINE |

## Set up your project: list programs in `shard.yml`

clear-ls learns which programs a project has from the `targets` in
`shard.yml`. Without them, it falls back to everything under `src/`. A file
that no target includes is compiled on its own, so it can report false errors
when it depends on another file's `require`s. List every program:

```yaml
targets:
  server:
    main: src/server.cr
  manage:
    main: manage.cr
```

Targets don't change dependency resolution. They only define what
`shards build` builds. You can also set the programs with the
`compiler.entries` setting.

The compiler reads files from disk, so diagnostics describe the last saved
version of a file. Everything else uses the text in the buffer.

## Cache

- Stdlib and shard declarations are cached in `~/.cache/clear-ls` (on macOS,
  `~/Library/Caches/clear-ls`; override with `CLEAR_LS_CACHE_DIR`). All
  projects share this cache.
- The stdlib's compiler facts are cached there too, for each Crystal version
  and target.
- Project declarations and the last compiler facts are cached in
  `<project>/.clear-ls/cache/`. That directory contains its own `.gitignore`.

When you upgrade clear-ls or Crystal, or change the target, the cache is
rebuilt automatically. A damaged cache file is ignored. To start from scratch,
run `clear-ls cache clear`, or send the `clearLs/clearCache` request from your
editor.

## Configuration

Pass settings as `initializationOptions`, or under `clearLs` with
`workspace/didChangeConfiguration`. Available groups: `compiler.*`,
`completion.*`, `inlayHints.*`, `references.*`, `budgets.*`, `cache.*` and
`warmup.*`. Each setting is documented in
[docs/settings.md](settings.md).

