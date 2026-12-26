# Showcase generator (`tools/showcase/`)

Generates the PNG and animated GIF assets embedded in [`docs/showcase.md`](../../docs/showcase.md)
from **real `opal lsp` responses** (no hand-faked hover/hint/completion text).

## Requirements

- A built `opal` binary (`make release`, or `OPAL_BIN=/path/to/opal`; falls back to `~/.local/bin/opal`).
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
| `fixtures/` | Self-contained Crystal project (`shard.yml` + `src/*.cr`) analyzed by `opal` |
| `lsp_export.py` | Wraps `tools/lsp_client.py` to query a real `opal lsp` over stdio |
| `renderer.py` | Tokyo Night HTML/CSS editor-card renderer + headless Chrome PNG/GIF builder |
| `scenarios.py` | Declarative registry of showcase scenarios (`@scenario(...)`) |
| `generate.py` | CLI entrypoint |

## Adding a new scenario

1. Add a fixture file under `tools/showcase/fixtures/src/` (and `require` it from `src/main.cr` if it should join the shared program view).
2. Add a `@scenario("my-id", "my-id.png", "My Title")` function in `tools/showcase/scenarios.py`.
3. Run `make showcase SHOWCASE_ONLY=my-id` and embed `assets/showcase/my-id.png` in `docs/showcase.md`.
