from __future__ import annotations
import os
import sys
import tempfile
import textwrap
import unittest

TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if TOOLS_DIR not in sys.path:
    sys.path.insert(0, TOOLS_DIR)

from lsp_client import (  # noqa: E402
    Client,
    SUITE_CAPABILITIES,
    apply_text_edits,
    extract_workspace_edits,
    path_for,
    uri_for,
)


MOCK_SERVER_PY = textwrap.dedent(
    """
    import json, sys

    def send(msg):
        body = json.dumps(msg).encode("utf-8")
        sys.stdout.write(f"Content-Length: {len(body)}\\r\\n\\r\\n")
        sys.stdout.flush()
        sys.stdout.buffer.write(body)
        sys.stdout.buffer.flush()

    def recv():
        n = None
        while True:
            line = sys.stdin.buffer.readline()
            if not line:
                return None
            line = line.strip()
            if not line:
                break
            k, v = line.split(b":", 1)
            if k.lower() == b"content-length":
                n = int(v.strip())
        if n is None:
            return None
        return json.loads(sys.stdin.buffer.read(n))

    srv_id = 100
    while True:
        msg = recv()
        if msg is None:
            break
        method = msg.get("method")
        if method == "initialize":
            send({
                "jsonrpc": "2.0",
                "id": msg["id"],
                "result": {
                    "capabilities": {
                        "hoverProvider": True,
                        "completionProvider": {"triggerCharacters": ["."]},
                    }
                },
            })
        elif method == "initialized":
            # Issue a server->client request to verify the client auto-replies.
            srv_id += 1
            send({
                "jsonrpc": "2.0",
                "id": srv_id,
                "method": "window/workDoneProgress/create",
                "params": {"token": "tok-1"},
            })
            reply = recv()
            assert reply and reply.get("id") == srv_id and "result" in reply
            send({
                "jsonrpc": "2.0",
                "method": "$/progress",
                "params": {"token": "tok-1", "value": {"kind": "begin", "title": "Indexing"}},
            })
            send({
                "jsonrpc": "2.0",
                "method": "$/progress",
                "params": {"token": "tok-1", "value": {"kind": "end"}},
            })
        elif method == "textDocument/didOpen":
            uri = msg["params"]["textDocument"]["uri"]
            send({
                "jsonrpc": "2.0",
                "method": "textDocument/publishDiagnostics",
                "params": {
                    "uri": uri,
                    "diagnostics": [{"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}}, "severity": 1, "message": "boom"}],
                },
            })
        elif method == "textDocument/hover":
            send({
                "jsonrpc": "2.0",
                "id": msg["id"],
                "result": {"contents": {"kind": "markdown", "value": "```crystal\\nx : Int32\\n```"}},
            })
        elif method == "shutdown":
            send({"jsonrpc": "2.0", "id": msg["id"], "result": None})
        elif method == "exit":
            break
    """
)


class TestLspClient(unittest.TestCase):
    def test_multi_server_handshake_server_request_progress_and_diagnostics(self) -> None:
        with tempfile.TemporaryDirectory(prefix="lsp-client-test-") as td:
            srv_path = os.path.join(td, "mock_server.py")
            with open(srv_path, "w", encoding="utf-8") as f:
                f.write(MOCK_SERVER_PY)
            src_path = os.path.join(td, "app.cr")
            with open(src_path, "w", encoding="utf-8") as f:
                f.write("x = 1\n")

            client = Client(
                td,
                cmd=[sys.executable, srv_path],
                capabilities=SUITE_CAPABILITIES,
            )
            try:
                self.assertTrue(client.supports("hoverProvider"))
                self.assertTrue(client.supports("completionProvider.triggerCharacters"))
                self.assertFalse(client.supports("definitionProvider"))
                self.assertTrue(client.wait_progress_done(timeout=5.0, settle=0.05))
                self.assertEqual(len(client.server_requests), 1)
                self.assertEqual(client.server_requests[0]["method"], "window/workDoneProgress/create")

                client.open(src_path)
                diags = client.wait_diagnostics(src_path, timeout=5.0)
                self.assertIsNotNone(diags)
                self.assertEqual(len(diags or []), 1)
                self.assertEqual((diags or [])[0]["message"], "boom")

                raw, ms = client.request_raw("textDocument/hover", client.at(src_path, 0, 0))
                self.assertGreaterEqual(ms, 0.0)
                self.assertIn("Int32", raw["result"]["contents"]["value"])
            finally:
                client.close()

    def test_apply_text_edits_ascii_and_utf16(self) -> None:
        # Emoji '😀' is 2 UTF-16 code units, 1 Python code point.
        text = "a = \"😀\"\nb = 1\n"
        edits = [
            {
                "range": {"start": {"line": 0, "character": 7}, "end": {"line": 0, "character": 8}},
                "newText": "\"!",
            },
            {
                "range": {"start": {"line": 1, "character": 4}, "end": {"line": 1, "character": 5}},
                "newText": "42",
            },
        ]
        self.assertEqual(apply_text_edits(text, edits), "a = \"😀\"!\nb = 42\n")

    def test_extract_workspace_edits_both_formats(self) -> None:
        u1 = uri_for("/tmp/a.cr")
        u2 = uri_for("/tmp/b.cr")
        edit = {
            "changes": {u1: [{"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}}, "newText": "A"}]},
            "documentChanges": [
                {"textDocument": {"uri": u2, "version": 1}, "edits": [{"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}}, "newText": "B"}]}
            ],
        }
        by_uri = extract_workspace_edits(edit)
        self.assertEqual(set(by_uri.keys()), {u1, u2})
        self.assertEqual(path_for(u1), "/tmp/a.cr")


if __name__ == "__main__":
    unittest.main()
