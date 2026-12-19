# Showcase generator (`tools/showcase/`)

Generates the PNG and animated GIF assets embedded in [`docs/showcase.md`](../../docs/showcase.md)
from **real `clear-ls lsp` responses** (no hand-faked hover/hint/completion text).

## Requirements

- A built `clear-ls` binary (`make release`, or `CLEAR_LS_BIN=/path/to/clear-ls`; falls back to `~/.local/bin/clear-ls`).
- Python 3 with Pillow (`PIL`).
- Google Chrome / Chromium (auto-detected on macOS/Linux, or set `CHROME_BIN`).

## Usage

```sh
# Regenerate all showcase assets into docs/assets/showcase/
make showcase

# Regenerate specific cards only
make showcase SHOWCASE_ONLY=hover-docs,completion-do-snippet

# List all registered scenarios
python3 tools/showcase/generate.py --list
```

## Layout

| File | Role |
|---|---|
| `fixtures/` | Self-contained Crystal project (`shard.yml` + `src/*.cr`) analyzed by `clear-ls` |
| `lsp_export.py` | Wraps `tools/lsp_client.py` to query a real `clear-ls lsp` over stdio |
| `renderer.py` | Tokyo Night HTML/CSS editor-card renderer + headless Chrome PNG/GIF builder |
| `scenarios.py` | Declarative registry of showcase scenarios (`@scenario(...)`) |
| `generate.py` | CLI entrypoint |

## Adding a new scenario

1. Add a fixture file under `tools/showcase/fixtures/src/` (and `require` it from `src/main.cr` if it should join the shared program view).
2. Add a `@scenario("my-id", "my-id.png", "My Title")` function in `tools/showcase/scenarios.py`.
3. Run `make showcase SHOWCASE_ONLY=my-id` and embed `assets/showcase/my-id.png` in `docs/showcase.md`.
