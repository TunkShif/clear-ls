from __future__ import annotations
"""Drive a real `clear-ls lsp` process to export grounded LSP responses for
showcase scenarios. Reuses `tools/lsp_client.py`."""

import os
import shutil
import sys
import tempfile
import time
from pathlib import Path

TOOLS_DIR = Path(__file__).resolve().parent.parent
REPO_ROOT = TOOLS_DIR.parent
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import lsp_client  # noqa: E402


def resolve_binary() -> str:
    env_bin = os.environ.get("CLEAR_LS_BIN")
    if env_bin and os.path.isfile(env_bin):
        return env_bin
    for cand in [
        REPO_ROOT / "bin" / "clear-ls",
        Path.home() / ".local" / "bin" / "clear-ls",
    ]:
        if cand.is_file():
            return str(cand)
    found = shutil.which("clear-ls")
    if found:
        return found
    raise FileNotFoundError(
        "clear-ls binary not found. Build with `make release` or set CLEAR_LS_BIN."
    )


def server_version(binary: str) -> str:
    import subprocess

    out = subprocess.run(
        [binary, "version"], capture_output=True, text=True, check=False
    ).stdout.strip()
    if out:
        first = out.splitlines()[0]
        parts = first.split()
        if len(parts) >= 2:
            return parts[1]
    return "dev"


class ShowcaseSession:
    """Wraps a `clear-ls lsp` client rooted at a temporary copy of a fixture
    directory so edits/renames never dirty the checked-in fixtures."""

    def __init__(self, fixture_dir: Path, compiler: bool = False, init_options=None):
        self.binary = resolve_binary()
        os.environ["CLEAR_LS_BIN"] = self.binary
        lsp_client.BIN = self.binary

        self.tmp = Path(tempfile.mkdtemp(prefix="clear-ls-showcase-"))
        self.root = self.tmp / "project"
        shutil.copytree(fixture_dir, self.root)
        # Resolve macOS /var -> /private/var symlink so URIs match.
        self.root = self.root.resolve()
        self.version = server_version(self.binary)
        self.client = lsp_client.Client(
            str(self.root), compiler=compiler, init_options=init_options
        )
        self.opened: dict[str, str] = {}

    def path_of(self, rel: str) -> str:
        return str((self.root / rel).resolve())

    def rel_of_uri(self, uri: str) -> str:
        p = uri.replace("file://", "")
        try:
            return str(Path(p).resolve().relative_to(self.root))
        except ValueError:
            return Path(p).name

    def open_file(self, rel: str) -> str:
        full = self.path_of(rel)
        text = self.client.open(full)
        self.opened[rel] = text
        return text

    def change_file(self, rel: str, text: str) -> None:
        full = self.path_of(rel)
        self.client.change(full, text)
        self.opened[rel] = text

    def inlay_hints(self, rel: str) -> list[dict]:
        full = self.path_of(rel)
        lines = self.opened[rel].splitlines()
        res = self.client.request(
            "textDocument/inlayHint",
            {
                "textDocument": {"uri": "file://" + full},
                "range": {
                    "start": {"line": 0, "character": 0},
                    "end": {"line": len(lines) + 1, "character": 0},
                },
            },
        )
        return res if isinstance(res, list) else []

    def hover(self, rel: str, line: int, col: int) -> dict | None:
        res = self.client.request("textDocument/hover", self.client.at(self.path_of(rel), line, col))
        return res if isinstance(res, dict) and "contents" in res else None

    def signature_help(self, rel: str, line: int, col: int) -> dict | None:
        res = self.client.request(
            "textDocument/signatureHelp", self.client.at(self.path_of(rel), line, col)
        )
        return res if isinstance(res, dict) and "signatures" in res else None

    def completion(self, rel: str, line: int, col: int) -> list[dict]:
        res = self.client.request(
            "textDocument/completion", self.client.at(self.path_of(rel), line, col)
        )
        if isinstance(res, dict) and isinstance(res.get("items"), list):
            return res["items"]
        if isinstance(res, list):
            return res
        return []

    def definition(self, rel: str, line: int, col: int) -> list[dict]:
        res = self.client.request(
            "textDocument/definition", self.client.at(self.path_of(rel), line, col)
        )
        if isinstance(res, list):
            return res
        if isinstance(res, dict) and "uri" in res:
            return [res]
        return []

    def references(self, rel: str, line: int, col: int, include_decl: bool = True) -> list[dict]:
        params = self.client.at(self.path_of(rel), line, col)
        params["context"] = {"includeDeclaration": include_decl}
        res = self.client.request("textDocument/references", params)
        return res if isinstance(res, list) else []

    def code_actions(self, rel: str, line: int, col: int, end_col: int | None = None) -> list[dict]:
        full = self.path_of(rel)
        res = self.client.request(
            "textDocument/codeAction",
            {
                "textDocument": {"uri": "file://" + full},
                "range": {
                    "start": {"line": line, "character": col},
                    "end": {"line": line, "character": end_col if end_col is not None else col},
                },
                "context": {"diagnostics": []},
            },
        )
        return res if isinstance(res, list) else []

    def rename(self, rel: str, line: int, col: int, new_name: str) -> dict | None:
        params = self.client.at(self.path_of(rel), line, col)
        params["newName"] = new_name
        res = self.client.request("textDocument/rename", params)
        return res if isinstance(res, dict) and "changes" in res else None

    def wait_diagnostics(self, rel: str, timeout: float = 15.0) -> list[dict]:
        target_uri = "file://" + self.path_of(rel)
        deadline = time.time() + timeout
        while time.time() < deadline:
            for note in list(self.client.notes):
                if note.get("method") == "textDocument/publishDiagnostics":
                    params = note.get("params", {})
                    if params.get("uri") == target_uri and params.get("diagnostics"):
                        return params["diagnostics"]
            time.sleep(0.15)
        return []

    def close(self) -> None:
        try:
            self.client.close()
        finally:
            shutil.rmtree(self.tmp, ignore_errors=True)
