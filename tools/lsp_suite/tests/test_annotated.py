import os
from pathlib import Path
import sys
import tempfile
import textwrap
import unittest

TOOLS_DIR = str(Path(__file__).resolve().parents[2])
if TOOLS_DIR not in sys.path:
    sys.path.insert(0, TOOLS_DIR)

from lsp_suite.annotated import EditDirective, MarkerAssertion, parse_annotated_text, run_annotated_file  # noqa: E402
from lsp_suite.assertions import PASS, SuiteSession  # noqa: E402
from lsp_suite.scenarios import execute_scenario_steps  # noqa: E402


class StubClient:
    def __init__(self) -> None:
        self.server_capabilities = {
            "hoverProvider": True,
            "definitionProvider": True,
            "foldingRangeProvider": True,
            "selectionRangeProvider": True,
            "documentLinkProvider": True,
            "documentFormattingProvider": True,
            "workspaceSymbolProvider": True,
        }
        self.changed: list[tuple[str, str]] = []

    def supports(self, cap: str) -> bool:
        cur = self.server_capabilities
        for p in cap.split("."):
            if not isinstance(cur, dict) or p not in cur:
                return False
            cur = cur[p]
        return bool(cur)

    @staticmethod
    def at(path: str, line: int, character: int) -> dict:
        return {"textDocument": {"uri": "file://" + path}, "position": {"line": line, "character": character}}

    def change(self, path: str, text: str) -> None:
        self.changed.append((path, text))

    def request_raw(self, method: str, params: dict, timeout: float = 30.0):
        if method == "textDocument/hover":
            return {"jsonrpc": "2.0", "id": 1, "result": {"contents": {"value": "```crystal\nx : Int32 | Nil\n```"}}}, 0.5
        if method == "textDocument/definition":
            uri = params["textDocument"]["uri"]
            return {"jsonrpc": "2.0", "id": 2, "result": [{"uri": uri, "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}}}]}, 0.5
        if method == "textDocument/foldingRange":
            return {"jsonrpc": "2.0", "id": 3, "result": [{"startLine": 0, "endLine": 4}]}, 0.5
        if method == "textDocument/selectionRange":
            r = {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 5}}
            return {"jsonrpc": "2.0", "id": 4, "result": [{"range": r, "parent": {"range": r}}]}, 0.5
        if method == "textDocument/documentLink":
            return {"jsonrpc": "2.0", "id": 5, "result": [{"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 5}}, "target": "file:///tmp/b.cr"}]}, 0.5
        if method == "textDocument/formatting":
            return {"jsonrpc": "2.0", "id": 6, "result": [{"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 7}}, "newText": "x = 1"}]}, 0.5
        if method == "workspace/symbol":
            return {"jsonrpc": "2.0", "id": 7, "result": [{"name": "User", "kind": 5, "location": {"uri": "file:///tmp/a.cr", "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 4}}}}]}, 0.5
        return {"jsonrpc": "2.0", "id": 99, "result": None}, 0.5


class TestAnnotatedAndScenarios(unittest.TestCase):
    def test_parse_stacked_carets_and_edits(self) -> None:
        src = textwrap.dedent(
            """\
            x = 1
            # ^ hover:Int32? def:1
            #   ^ hover~:"Int32"
            # @edit line=1 text=x = 2
            # @at line=1 col=0 hover:Int32?
            """
        )
        steps = parse_annotated_text(src)
        self.assertEqual(len(steps), 4)
        self.assertIsInstance(steps[0], MarkerAssertion)
        self.assertEqual((steps[0].line_0, steps[0].col_0), (0, 2))
        self.assertEqual(steps[0].directives, ["hover:Int32?", "def:1"])
        self.assertIsInstance(steps[1], MarkerAssertion)
        self.assertEqual((steps[1].line_0, steps[1].col_0), (0, 4))
        self.assertIsInstance(steps[2], EditDirective)
        self.assertEqual(steps[2].text, "x = 2")
        self.assertIsInstance(steps[3], MarkerAssertion)
        self.assertEqual((steps[3].line_0, steps[3].col_0), (0, 0))

    def test_run_annotated_and_extended_matchers(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "src" / "a.cr"
            p.parent.mkdir(parents=True, exist_ok=True)
            src = "x   = 1\n# ^ hover:Int32? def:1 fold+:1 sel+:2\n# @edit line=1 text=x = 2\n"
            p.write_text(src, encoding="utf-8")

            client = StubClient()
            sess = SuiteSession(client, td, server_name="stub")
            sess.texts["src/a.cr"] = src
            count = run_annotated_file(sess, "src/a.cr")
            self.assertEqual(count, 4)
            self.assertTrue(all(r.status == PASS for r in sess.records))
            self.assertEqual(len(client.changed), 1)

            execute_scenario_steps(
                sess,
                [
                    {"action": "workspace_symbol", "query": "User", "expect_names": ["User"]},
                    {"action": "document_links", "file": "src/a.cr", "expect_targets": ["b.cr"]},
                    {"action": "formatting", "file": "src/a.cr", "expect_contains": ["x = 1"]},
                ],
            )
            self.assertEqual(len(sess.records), 7)
            self.assertTrue(all(r.status == PASS for r in sess.records))


if __name__ == "__main__":
    unittest.main()
