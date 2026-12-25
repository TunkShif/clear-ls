import json
from pathlib import Path
import sys
import tempfile
import unittest

TOOLS_DIR = str(Path(__file__).resolve().parents[2])
if TOOLS_DIR not in sys.path:
    sys.path.insert(0, TOOLS_DIR)

from lsp_suite.audit import utf16_col, validate_range, validate_response_invariants  # noqa: E402
from lsp_suite.review import (  # noqa: E402
    adjudication_key,
    export_unsure_jsonl,
    format_adjudicated_report,
    import_verdicts_jsonl,
    load_cache,
    run_review_cmd,
    suggest_normalizer_rules,
)


class TestAuditValidators(unittest.TestCase):
    def test_utf16_col_multibyte_and_emoji(self) -> None:
        line = '  tag = "café 中文 😀"; x'
        # 😀 is 1 Python code point but 2 UTF-16 code units.
        idx_x = line.index("; x") + 2
        self.assertEqual(utf16_col(line, idx_x), idx_x + 1)

    def test_validate_range_and_invariants(self) -> None:
        self.assertIsNone(validate_range({"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 5}}))
        self.assertIsNotNone(validate_range({"start": {"line": 2, "character": 0}, "end": {"line": 1, "character": 0}}))
        self.assertIsNotNone(validate_range({"start": {"line": -1, "character": 0}, "end": {"line": 0, "character": 0}}))

        self.assertIsNone(validate_response_invariants("textDocument/semanticTokens/full", {"data": [0, 1, 3, 2, 0]}))
        self.assertIsNotNone(validate_response_invariants("textDocument/semanticTokens/full", {"data": [0, 1, 3]}))
        self.assertIsNotNone(validate_response_invariants("textDocument/foldingRange", [{"startLine": 5, "endLine": 2}]))
        self.assertIsNone(
            validate_response_invariants(
                "textDocument/definition",
                [{"targetUri": "file:///a.cr", "targetRange": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 4}}}],
            )
        )


class TestReviewWorkflow(unittest.TestCase):
    def _sample_report(self) -> dict:
        return {
            "servers": [
                {
                    "name": "clear-ls",
                    "summary": {"PASS": 10, "FAIL": 0, "UNSURE": 1, "UNSUPPORTED": 0, "ERROR": 0, "PROTOCOL_FAIL": 0, "SKIP": 0, "TOTAL": 11},
                }
            ],
            "unsure_queue": [
                {
                    "server": "clear-ls",
                    "suite": "demo",
                    "check": "hover x",
                    "method": "textDocument/hover",
                    "detail": "expected type 'Int32' not matched",
                    "context": {
                        "snippet": "1: x = foo",
                        "position": {"line": 1, "character": 0},
                        "expected": {"type": "Int32"},
                        "raw_response": "```crystal\nx : ::Int32\n```",
                        "reason": "format variant",
                    },
                }
            ],
        }

    def test_export_import_and_suggest_rules(self) -> None:
        rep = self._sample_report()
        key = adjudication_key(rep["unsure_queue"][0])
        with tempfile.TemporaryDirectory() as td:
            cache_path = str(Path(td) / "adjudications.json")
            export_path = str(Path(td) / "unsure.jsonl")
            verdicts_path = str(Path(td) / "verdicts.jsonl")

            n_exp = export_unsure_jsonl(rep, {}, export_path)
            self.assertEqual(n_exp, 1)
            exported = json.loads(Path(export_path).read_text(encoding="utf-8").strip())
            self.assertEqual(exported["key"], key)
            self.assertIn("PASS_AI", exported["prompt"])

            Path(verdicts_path).write_text(
                json.dumps({"key": key, "verdict": "PASS_AI", "reason": "Root-qualified ::Int32 matches Int32"}) + "\n",
                encoding="utf-8",
            )
            cache: dict = {}
            n_imp = import_verdicts_jsonl(verdicts_path, cache, cache_path, report=rep)
            self.assertEqual(n_imp, 1)

            reloaded = load_cache(cache_path)
            self.assertEqual(reloaded[key]["verdict"], "PASS_AI")
            # Re-exporting now sees 0 uncached items!
            self.assertEqual(export_unsure_jsonl(rep, reloaded, export_path), 0)

            summary = format_adjudicated_report(rep, reloaded)
            self.assertIn("| `clear-ls` | 10 | 0 | 1 | 1 | 0 | 0 | 0 |", summary)
            self.assertIn("Root-qualified ::Int32 matches Int32", summary)

            rules = suggest_normalizer_rules(reloaded)
            self.assertIn("textDocument/hover", rules)

    def test_review_cmd_integration(self) -> None:
        rep = self._sample_report()
        with tempfile.TemporaryDirectory() as td:
            cache_path = str(Path(td) / "cache.json")
            cache: dict = {}
            cmd = f'{sys.executable} -c \'import json; print(json.dumps({{"verdict": "PARTIAL_AI", "reason": "mock ok"}}))\''
            n = run_review_cmd(rep, cache, cache_path, cmd)
            self.assertEqual(n, 1)
            # Second run hits cache (0 invocations).
            self.assertEqual(run_review_cmd(rep, cache, cache_path, cmd), 0)


if __name__ == "__main__":
    unittest.main()
