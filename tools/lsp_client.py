"""Stdio LSP client for tool scripts and tools/lsp_suite.

Supports arbitrary LSP server commands (not only clear-ls), server-to-client
request handling, progress/diagnostic waiters, UTF-16 TextEdit application,
and cross-platform OS memory helpers while staying backwards-compatible with
soak.py, sweep.py, warm.py, session_bench.py, and tools/showcase/lsp_export.py.
"""
import json
import os
import re
import shlex
import subprocess
import sys
import threading
import time
from collections.abc import Callable
from typing import Any
from urllib.parse import unquote, urlparse

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("CLEAR_LS_BIN", os.path.join(REPO, "bin", "clear-ls"))

# Rich client capabilities used by tools/lsp_suite so servers advertise their
# full feature surface (hover markdown, snippets, workDoneProgress, etc.).
SUITE_CAPABILITIES: dict[str, Any] = {
    "general": {
        "positionEncodings": ["utf-16"],
    },
    "window": {
        "workDoneProgress": True,
    },
    "workspace": {
        "workspaceFolders": True,
        "configuration": True,
        "applyEdit": True,
        "workspaceEdit": {
            "documentChanges": True,
        },
        "symbol": {
            "dynamicRegistration": False,
        },
    },
    "textDocument": {
        "synchronization": {
            "didSave": True,
            "willSave": False,
            "willSaveWaitUntil": False,
        },
        "hover": {
            "contentFormat": ["markdown", "plaintext"],
        },
        "completion": {
            "completionItem": {
                "snippetSupport": True,
                "documentationFormat": ["markdown", "plaintext"],
                "insertTextModeSupport": {"valueSet": [1, 2]},
            },
        },
        "signatureHelp": {
            "signatureInformation": {
                "documentationFormat": ["markdown", "plaintext"],
                "parameterInformation": {"labelOffsetSupport": True},
                "activeParameterSupport": True,
            },
        },
        "definition": {"linkSupport": True},
        "declaration": {"linkSupport": True},
        "typeDefinition": {"linkSupport": True},
        "implementation": {"linkSupport": True},
        "documentSymbol": {"hierarchicalDocumentSymbolSupport": True},
        "codeAction": {
            "codeActionLiteralSupport": {
                "codeActionKind": {
                    "valueSet": ["", "quickfix", "refactor", "source"],
                },
            },
        },
        "rename": {"prepareSupport": True},
        "publishDiagnostics": {"relatedInformation": True},
        "inlayHint": {"dynamicRegistration": False},
        "semanticTokens": {
            "requests": {"full": True},
            "tokenTypes": [
                "namespace", "type", "class", "enum", "interface", "struct",
                "typeParameter", "parameter", "variable", "property",
                "enumMember", "function", "method", "macro", "keyword",
                "modifier", "comment", "string", "number", "regexp", "operator",
            ],
            "tokenModifiers": [
                "declaration", "definition", "readonly", "static",
                "deprecated", "abstract", "async", "modification",
                "documentation", "defaultLibrary",
            ],
            "formats": ["relative"],
        },
        "callHierarchy": {"dynamicRegistration": False},
        "typeHierarchy": {"dynamicRegistration": False},
    },
}


def uri_for(path: str) -> str:
    return "file://" + os.path.abspath(path)


def path_for(uri: str) -> str:
    if uri.startswith("file://"):
        parsed = urlparse(uri)
        return unquote(parsed.path)
    return uri


def _utf16_col_to_index(line: str, utf16_col: int) -> int:
    """Converts a 0-based UTF-16 code-unit offset within *line* to a Python str index."""
    if utf16_col <= 0:
        return 0
    units = 0
    for idx, ch in enumerate(line):
        if units >= utf16_col:
            return idx
        units += 2 if ord(ch) > 0xFFFF else 1
    return len(line)


def _position_to_offset(text: str, line: int, character: int) -> int:
    """Converts an LSP (line, UTF-16 character) position to a Python string offset."""
    if line < 0:
        return 0
    lines = text.splitlines(keepends=True)
    if line >= len(lines):
        return len(text)
    base = sum(len(l) for l in lines[:line])
    raw_line = lines[line]
    content = raw_line[:-2] if raw_line.endswith("\r\n") else (
        raw_line[:-1] if raw_line.endswith(("\n", "\r")) else raw_line
    )
    return base + _utf16_col_to_index(content, character)


def apply_text_edits(text: str, edits: list[dict[str, Any]]) -> str:
    """Applies LSP TextEdits deterministically to *text*."""
    if not edits:
        return text
    indexed = []
    for i, edit in enumerate(edits):
        rng = edit["range"]
        start = _position_to_offset(text, rng["start"]["line"], rng["start"]["character"])
        end = _position_to_offset(text, rng["end"]["line"], rng["end"]["character"])
        indexed.append((start, end, i, edit.get("newText", "")))
    # Apply from end to start; stable on equal offsets via reverse original index.
    indexed.sort(key=lambda item: (item[0], item[1], item[2]), reverse=True)
    out = text
    for start, end, _, new_text in indexed:
        out = out[:start] + new_text + out[end:]
    return out


def extract_workspace_edits(workspace_edit: dict[str, Any]) -> dict[str, list[dict[str, Any]]]:
    """Normalizes WorkspaceEdit `changes` and `documentChanges` into {uri: [TextEdit]}."""
    by_uri: dict[str, list[dict[str, Any]]] = {}
    changes = workspace_edit.get("changes")
    if isinstance(changes, dict):
        for uri, edits in changes.items():
            if isinstance(edits, list):
                by_uri.setdefault(uri, []).extend(edits)
    doc_changes = workspace_edit.get("documentChanges")
    if isinstance(doc_changes, list):
        for change in doc_changes:
            if not isinstance(change, dict):
                continue
            td = change.get("textDocument")
            edits = change.get("edits")
            if isinstance(td, dict) and isinstance(td.get("uri"), str) and isinstance(edits, list):
                by_uri.setdefault(td["uri"], []).extend(edits)
    return by_uri


class Client:
    def __init__(
        self,
        root: str,
        compiler: bool = False,
        init_options: dict[str, Any] | None = None,
        folders: list[str] | None = None,
        *,
        cmd: list[str] | None = None,
        env: dict[str, str] | None = None,
        capabilities: dict[str, Any] | None = None,
        stderr_path: str | None = None,
        init_timeout: float = 120.0,
        language_id: str = "crystal",
    ):
        self.root = root
        self.language_id = language_id
        self._stderr_file = None
        if cmd is None:
            # Backwards-compatible default for clear-ls scripts (soak/sweep/warm/showcase).
            extra = shlex.split(os.environ.get("CLEAR_LS_ARGS", ""))
            args = [BIN, "lsp"] + extra
            default_clear_ls = True
        else:
            args = list(cmd)
            default_clear_ls = False

        proc_env = os.environ.copy()
        if env:
            proc_env.update(env)

        stderr_target: Any = subprocess.DEVNULL
        if stderr_path:
            os.makedirs(os.path.dirname(os.path.abspath(stderr_path)), exist_ok=True)
            self._stderr_file = open(stderr_path, "wb")
            stderr_target = self._stderr_file

        self.cmd = args
        self.p = subprocess.Popen(
            args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=stderr_target,
            cwd=root,
            env=proc_env,
        )
        self.nid = 0
        self.responses: dict[int, tuple[dict[str, Any], float]] = {}
        self.cond = threading.Condition()
        self._write_lock = threading.Lock()
        self.notes: list[dict[str, Any]] = []
        self.server_requests: list[dict[str, Any]] = []
        self.diagnostics_by_uri: dict[str, list[dict[str, Any]]] = {}
        self.progress: dict[str, dict[str, Any]] = {}
        self.versions: dict[str, int] = {}
        self.closed = False
        self.reader_error: Exception | None = None
        self._reader_thread = threading.Thread(target=self._reader, daemon=True)
        self._reader_thread.start()

        if default_clear_ls:
            opts: dict[str, Any] = dict(init_options or {})
            if not compiler:
                opts.setdefault("compiler", {"enabled": False})
            # A cold server, so a measurement is not helped by warm-up; warm.py
            # turns it on.
            opts.setdefault("warmup", {"enabled": False})
        else:
            opts = dict(init_options) if init_options is not None else {}

        caps = (
            capabilities
            if capabilities is not None
            else {"general": {"positionEncodings": ["utf-16"]}}
        )
        init: dict[str, Any] = {
            "processId": os.getpid(),
            "rootUri": uri_for(root),
            "rootPath": os.path.abspath(root),
            "capabilities": caps,
        }
        if opts or default_clear_ls:
            init["initializationOptions"] = opts
        # folders: extra workspace folders after *root* (multi-root).
        if folders:
            init["workspaceFolders"] = [
                {"uri": uri_for(f), "name": os.path.basename(f)}
                for f in [root] + list(folders)
            ]
        else:
            init["workspaceFolders"] = [
                {"uri": uri_for(root), "name": os.path.basename(os.path.abspath(root))}
            ]

        self.init_result = self.request("initialize", init, timeout=init_timeout)
        self.server_capabilities: dict[str, Any] = (
            self.init_result.get("capabilities", {})
            if isinstance(self.init_result, dict)
            else {}
        )
        self.notify("initialized", {})

    def supports(self, capability: str) -> bool:
        """Checks whether the server advertised *capability* (supports dotted paths)."""
        cur: Any = self.server_capabilities
        for part in capability.split("."):
            if not isinstance(cur, dict) or part not in cur:
                return False
            cur = cur[part]
        if isinstance(cur, bool):
            return cur
        return cur is not None

    def _reader(self) -> None:
        out = self.p.stdout
        assert out is not None
        try:
            while True:
                n = None
                while True:
                    line = out.readline()
                    if not line:
                        return
                    line = line.strip()
                    if not line:
                        break
                    if b":" not in line:
                        continue
                    k, v = line.split(b":", 1)
                    if k.lower() == b"content-length":
                        n = int(v.strip())
                if n is None:
                    continue
                raw = out.read(n)
                if len(raw) < n:
                    return
                msg = json.loads(raw)
                if "id" in msg and "method" not in msg:
                    with self.cond:
                        self.responses[msg["id"]] = (msg, time.time())
                        self.cond.notify_all()
                elif "id" in msg and "method" in msg:
                    # Server-to-client request: record and reply so the server never blocks.
                    self._handle_server_request(msg)
                    with self.cond:
                        self.server_requests.append(msg)
                        self.notes.append(msg)
                        self.cond.notify_all()
                else:
                    self._record_notification(msg)
                    with self.cond:
                        self.notes.append(msg)
                        self.cond.notify_all()
        except Exception as exc:
            self.reader_error = exc
        finally:
            with self.cond:
                self.closed = True
                self.cond.notify_all()

    def _handle_server_request(self, msg: dict[str, Any]) -> None:
        method = msg.get("method")
        req_id = msg.get("id")
        params = msg.get("params") or {}
        if method == "workspace/configuration":
            items = params.get("items") if isinstance(params, dict) else []
            result: Any = [{} for _ in (items if isinstance(items, list) else [])]
        else:
            result = None
        try:
            self._send({"jsonrpc": "2.0", "id": req_id, "result": result})
        except Exception:
            pass

    def _record_notification(self, msg: dict[str, Any]) -> None:
        method = msg.get("method")
        params = msg.get("params")
        if not isinstance(params, dict):
            return
        if method == "textDocument/publishDiagnostics":
            uri = params.get("uri")
            diags = params.get("diagnostics")
            if isinstance(uri, str) and isinstance(diags, list):
                self.diagnostics_by_uri[uri] = diags
        elif method == "$/progress":
            tok = str(params.get("token", ""))
            val = params.get("value")
            if isinstance(val, dict):
                entry = self.progress.setdefault(
                    tok,
                    {"title": None, "kinds": [], "done": False, "messages": []},
                )
                if val.get("title"):
                    entry["title"] = val["title"]
                kind = val.get("kind")
                if kind:
                    entry["kinds"].append(kind)
                    if kind == "end":
                        entry["done"] = True
                if val.get("message"):
                    entry["messages"].append(val["message"])

    def _send(self, msg: dict[str, Any]) -> None:
        body = json.dumps(msg).encode("utf-8")
        payload = b"Content-Length: %d\r\n\r\n" % len(body) + body
        assert self.p.stdin is not None
        with self._write_lock:
            self.p.stdin.write(payload)
            self.p.stdin.flush()

    def notify(self, method: str, params: Any) -> None:
        self._send({"jsonrpc": "2.0", "method": method, "params": params})

    def send_request(self, method: str, params: Any) -> int:
        """Sends without waiting; returns the id."""
        with self._write_lock:
            self.nid += 1
            rid = self.nid
        self._send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        return rid

    def wait(self, rid: int, timeout: float = 120) -> tuple[dict[str, Any], float]:
        """(message, arrival time) of response *rid*."""
        deadline = time.time() + timeout
        with self.cond:
            while rid not in self.responses:
                if self.closed:
                    raise EOFError(f"server exited before answering request {rid} (rc={self.p.poll()})")
                left = deadline - time.time()
                if left <= 0:
                    raise TimeoutError(f"request {rid}")
                self.cond.wait(min(left, 0.25))
            return self.responses.pop(rid)

    def request_raw(self, method: str, params: Any, timeout: float = 120) -> tuple[dict[str, Any], float]:
        """Returns (full JSON-RPC response message, latency_ms)."""
        t0 = time.perf_counter()
        rid = self.send_request(method, params)
        msg, _ = self.wait(rid, timeout)
        ms = (time.perf_counter() - t0) * 1000.0
        return msg, ms

    def request(self, method: str, params: Any, timeout: float = 120) -> Any:
        """Result, or the error object (has "code")."""
        msg, _ = self.wait(self.send_request(method, params), timeout)
        return msg["result"] if "result" in msg else msg["error"]

    def cancel(self, rid: int) -> None:
        self.notify("$/cancelRequest", {"id": rid})

    def wait_notification(
        self,
        method: str,
        predicate: Callable[[dict[str, Any]], bool] | None = None,
        timeout: float = 15.0,
        start_index: int = 0,
    ) -> dict[str, Any] | None:
        """Waits for a notification with *method* matching *predicate*."""
        deadline = time.time() + timeout
        idx = start_index
        with self.cond:
            while True:
                while idx < len(self.notes):
                    note = self.notes[idx]
                    idx += 1
                    if note.get("method") == method:
                        params = note.get("params") or {}
                        if predicate is None or predicate(params):
                            return note
                if self.closed:
                    return None
                left = deadline - time.time()
                if left <= 0:
                    return None
                self.cond.wait(min(left, 0.25))

    def wait_progress_done(
        self,
        timeout: float = 30.0,
        settle: float = 0.25,
        start_timeout: float | None = 1.5,
    ) -> bool:
        """Waits until all seen `$/progress` tokens have ended and stay quiet for *settle* s.

        If *start_timeout* is set and no `$/progress` token appears within that window,
        returns False early instead of blocking until *timeout*.
        """
        t0 = time.time()
        deadline = t0 + timeout
        quiet_since: float | None = None
        while time.time() < deadline:
            with self.cond:
                active = any(not p["done"] for p in self.progress.values())
                seen = len(self.progress)
                if self.closed:
                    return False
            now = time.time()
            if seen == 0 and start_timeout is not None and (now - t0) >= start_timeout:
                return False
            if not active and seen > 0:
                if quiet_since is None:
                    quiet_since = now
                elif now - quiet_since >= settle:
                    return True
            else:
                quiet_since = None
            time.sleep(0.05)
        return False

    def latest_diagnostics(self, path: str) -> list[dict[str, Any]] | None:
        uri = uri_for(path)
        if uri in self.diagnostics_by_uri:
            return self.diagnostics_by_uri[uri]
        # Fallback for symlinked paths (e.g. macOS /var -> /private/var).
        real_uri = uri_for(os.path.realpath(path))
        return self.diagnostics_by_uri.get(real_uri)

    def wait_diagnostics(
        self,
        path: str,
        predicate: Callable[[list[dict[str, Any]]], bool] | None = None,
        timeout: float = 15.0,
    ) -> list[dict[str, Any]] | None:
        uris = {uri_for(path), uri_for(os.path.realpath(path))}
        deadline = time.time() + timeout
        with self.cond:
            while True:
                for u in uris:
                    if u in self.diagnostics_by_uri:
                        diags = self.diagnostics_by_uri[u]
                        if predicate is None or predicate(diags):
                            return diags
                if self.closed:
                    return None
                left = deadline - time.time()
                if left <= 0:
                    return None
                self.cond.wait(min(left, 0.2))

    def open(self, path: str, text: str | None = None) -> str:
        if text is None:
            with open(path, encoding="utf-8") as f:
                text = f.read()
        uri = uri_for(path)
        self.versions[uri] = 1
        self.notify(
            "textDocument/didOpen",
            {
                "textDocument": {
                    "uri": uri,
                    "languageId": self.language_id,
                    "version": 1,
                    "text": text,
                }
            },
        )
        return text

    def change(self, path: str, text: str) -> None:
        uri = uri_for(path)
        self.versions[uri] = self.versions.get(uri, 1) + 1
        self.notify(
            "textDocument/didChange",
            {
                "textDocument": {"uri": uri, "version": self.versions[uri]},
                "contentChanges": [{"text": text}],
            },
        )

    def change_edits(self, path: str, content_changes: list[dict[str, Any]]) -> None:
        uri = uri_for(path)
        self.versions[uri] = self.versions.get(uri, 1) + 1
        self.notify(
            "textDocument/didChange",
            {
                "textDocument": {"uri": uri, "version": self.versions[uri]},
                "contentChanges": content_changes,
            },
        )

    def save(self, path: str, text: str | None = None) -> None:
        uri = uri_for(path)
        params: dict[str, Any] = {"textDocument": {"uri": uri}}
        if text is not None:
            params["text"] = text
        self.notify("textDocument/didSave", params)

    def close_doc(self, path: str) -> None:
        uri = uri_for(path)
        self.notify("textDocument/didClose", {"textDocument": {"uri": uri}})

    def did_change_configuration(self, settings: dict[str, Any]) -> None:
        self.notify("workspace/didChangeConfiguration", {"settings": settings})

    @staticmethod
    def at(path: str, line: int, character: int) -> dict[str, Any]:
        return {
            "textDocument": {"uri": uri_for(path)},
            "position": {"line": line, "character": character},
        }

    def rss_mb(self) -> int:
        try:
            with open(f"/proc/{self.p.pid}/status") as f:
                for line in f:
                    if line.startswith("VmRSS:"):
                        return int(line.split()[1]) // 1024
        except FileNotFoundError:
            # No procfs (macOS): ps reports RSS in KiB.
            out = subprocess.run(
                ["ps", "-o", "rss=", "-p", str(self.p.pid)],
                capture_output=True,
                text=True,
            ).stdout.strip()
            return int(out) // 1024 if out else -1
        return -1

    # Memory criteria use what the kernel can't take back: VmRSS on Linux,
    # physical footprint on macOS (its RSS also counts freed malloc
    # regions it reclaims under pressure: ~155 vs ~105 MB on Marten).
    MEM = "footprint" if sys.platform == "darwin" else "RSS"

    def footprint_mb(self) -> int:
        out = subprocess.run(
            ["footprint", "-p", str(self.p.pid)],
            capture_output=True,
            text=True,
        ).stdout
        m = re.search(r"phys_footprint:\s+([\d.]+)\s*(B|KB|MB|GB)", out)
        if not m:
            return -1
        scale = {"B": 1 / 1048576, "KB": 1 / 1024, "MB": 1, "GB": 1024}[m.group(2)]
        return int(float(m.group(1)) * scale)

    def mem_mb(self) -> int:
        return self.footprint_mb() if self.MEM == "footprint" else self.rss_mb()

    def mem_text(self) -> str:
        """`RSS N MB`; on macOS `footprint N MB (RSS M MB)`."""
        if self.MEM == "footprint":
            return f"footprint {self.footprint_mb()} MB (RSS {self.rss_mb()} MB)"
        return f"RSS {self.rss_mb()} MB"

    def close(self) -> None:
        try:
            if self.p.poll() is None:
                self.request("shutdown", None, timeout=10)
                self.notify("exit", None)
                self.p.wait(timeout=10)
        except Exception:
            try:
                self.p.kill()
                self.p.wait(timeout=5)
            except Exception:
                pass
        finally:
            if self.p.stdin is not None:
                try:
                    self.p.stdin.close()
                except Exception:
                    pass
            if self._reader_thread.is_alive():
                self._reader_thread.join(timeout=2.0)
            if self.p.stdout is not None:
                try:
                    self.p.stdout.close()
                except Exception:
                    pass
            if self._stderr_file is not None:
                try:
                    self._stderr_file.close()
                except Exception:
                    pass
                self._stderr_file = None


def pos(text: str, needle: str, shift: int = 0) -> tuple[int, int]:
    off = text.index(needle) + shift
    before = text[:off]
    return before.count("\n"), off - (before.rfind("\n") + 1)


def percentile(values: list[float], p: float) -> float:
    if not values:
        return 0.0
    v = sorted(values)
    return v[min(len(v) - 1, int(round(p / 100.0 * (len(v) - 1))))]
