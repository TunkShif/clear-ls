import json
import os
import sys
import tempfile
import unittest

TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if TOOLS_DIR not in sys.path:
    sys.path.insert(0, TOOLS_DIR)

from lsp_suite.assertions import (  # noqa: E402
    ERROR,
    FAIL,
    PASS,
    PROTOCOL_FAIL,
    UNSUPPORTED,
    UNSURE,
    SuiteSession,
)
from lsp_suite.profiles import list_profiles, load_profile  # noqa: E402
from lsp_suite.report import (  # noqa: E402
    compare_reports,
    format_markdown_table,
    summarize_records,
)
from lsp_suite.types_norm import (  # noqa: E402
    extract_hover_text,
    extract_hover_type_candidates,
    hover_mentions_type,
    normalize_completion_label,
    normalize_crystal_type,
)


class FakeClient:
    """In-memory stub for testing SuiteSession's Stage 0 / 1 / 2 verdicts."""

    def __init__(self, caps: dict, responses: dict):
        self.server_capabilities = caps
        self._responses = responses

    def supports(self, cap: str) -> bool:
        cur = self.server_capabilities
        for p in cap.split("."):
            if not isinstance(cur, dict) or p not in cur:
                return False
            cur = cur[p]
        return bool(cur) if isinstance(cur, bool) else cur is not None

    @staticmethod
    def at(path: str, line: int, character: int) -> dict:
        return {"textDocument": {"uri": "file://" + path}, "position": {"line": line, "character": character}}

    def request_raw(self, method: str, params: dict, timeout: float = 30.0):
        resp = self._responses[method]
        if isinstance(resp, Exception):
            raise resp
        return resp, 1.5


class TestTypesNorm(unittest.TestCase):
    def test_normalize_crystal_type(self) -> None:
        self.assertEqual(normalize_crystal_type("String?"), "Nil | String")
        self.assertEqual(normalize_crystal_type("String | Nil"), "Nil | String")
        self.assertEqual(normalize_crystal_type("Int32 | String"), normalize_crystal_type("String | Int32"))
        self.assertEqual(normalize_crystal_type("::Array(::String?)"), "Array(Nil | String)")
        self.assertEqual(normalize_crystal_type("{Int32, String}"), "Tuple(Int32, String)")
        self.assertEqual(normalize_crystal_type("Array({Int32, String?})"), "Array(Tuple(Int32, Nil | String))")
        self.assertEqual(
            normalize_crystal_type("{a: Int32?, b: ::String}"),
            "NamedTuple(a: Int32 | Nil, b: String)",
        )
        self.assertEqual(
            normalize_crystal_type("NamedTuple(a: Int32?, b: ::String)"),
            "NamedTuple(a: Int32 | Nil, b: String)",
        )
        # Proc arrow literal forms <-> Proc(...) generic form
        self.assertEqual(normalize_crystal_type("Int32 -> String"), "Proc(Int32, String)")
        self.assertEqual(normalize_crystal_type("(Int32, String) -> Bool"), "Proc(Int32, String, Bool)")
        self.assertEqual(normalize_crystal_type("(Int32, String -> Bool)"), "Proc(Int32, String, Bool)")
        self.assertEqual(normalize_crystal_type("-> Nil"), "Proc(Nil)")
        self.assertEqual(normalize_crystal_type("() -> Int32"), "Proc(Int32)")
        self.assertEqual(normalize_crystal_type("(Int32 -> String)?"), "Nil | Proc(Int32, String)")
        self.assertEqual(normalize_crystal_type("Int32 -> String?"), "Proc(Int32, Nil | String)")
        self.assertEqual(normalize_crystal_type("Int32 -> String -> Bool"), "Proc(Int32, Proc(String, Bool))")
        self.assertEqual(
            normalize_crystal_type("Array(Int32 -> String)"),
            "Array(Proc(Int32, String))",
        )
        self.assertEqual(
            normalize_crystal_type("(::Pointer(Void), Void* -> Int32)"),
            "Proc(Pointer(Void), Pointer(Void), Int32)",
        )
        # Pointer, StaticArray, and Bytes shorthands
        self.assertEqual(normalize_crystal_type("Void*"), "Pointer(Void)")
        self.assertEqual(normalize_crystal_type("Int32**"), "Pointer(Pointer(Int32))")
        self.assertEqual(normalize_crystal_type("Int32[4]"), "StaticArray(Int32, 4)")
        self.assertEqual(normalize_crystal_type("Bytes"), "Slice(UInt8)")
        self.assertEqual(normalize_crystal_type("::Bytes?"), "Nil | Slice(UInt8)")

    def test_hover_mentions_type(self) -> None:
        ok, _ = hover_mentions_type("```crystal\nx : String | Nil\n```", "String?")
        self.assertTrue(ok)
        ok2, _ = hover_mentions_type("```crystal\ndef size : Int32\n```\n→ `Int32`", "Int32")
        self.assertTrue(ok2)
        ok3, _ = hover_mentions_type("```crystal\nx : Float64\n```", "String")
        self.assertFalse(ok3)
        ok4, _ = hover_mentions_type("```crystal\ncb : Int32, String -> Bool\n```", "Proc(Int32, String, Bool)")
        self.assertTrue(ok4)
        self.assertNotIn("String", extract_hover_type_candidates("```crystal\ncb : Int32 -> String\n```"))
        self.assertIn("Int32 -> String", extract_hover_type_candidates("```crystal\ncb : Int32 -> String\n```"))
        ok6, _ = hover_mentions_type("```crystal\nnt : {a: Int32, b: String}\n```", "NamedTuple(a: Int32, b: String)")
        self.assertTrue(ok6)

    def test_extract_hover_text_variants(self) -> None:
        self.assertEqual(extract_hover_text({"contents": {"kind": "markdown", "value": "hi"}}), "hi")
        self.assertEqual(extract_hover_text({"contents": "plain"}), "plain")
        self.assertEqual(extract_hover_text({"contents": ["a", {"value": "b"}]}), "a\nb")
        self.assertIsNone(extract_hover_text(None))

    def test_normalize_completion_label(self) -> None:
        self.assertEqual(normalize_completion_label("foo(x : Int32)"), "foo")
        self.assertEqual(normalize_completion_label("name ="), "name=")
        self.assertEqual(normalize_completion_label("div { … }"), "div")
        self.assertEqual(normalize_completion_label("red?"), "red?")
        self.assertEqual(normalize_completion_label("LibNativeMath::FloatBits"), "FloatBits")


class TestProfiles(unittest.TestCase):
    def test_builtin_profiles_load(self) -> None:
        names = list_profiles()
        for expected in ("clear-ls", "crystalline", "marmennill", "microlite"):
            self.assertIn(expected, names)
            prof = load_profile(expected)
            self.assertEqual(prof.name, expected)
            self.assertTrue(len(prof.build_cmd()) >= 1)

    def test_toml_profile_load(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = os.path.join(td, "custom.toml")
            with open(p, "w", encoding="utf-8") as f:
                f.write('name = "custom"\ncmd = ["custom-lsp", "--stdio"]\nreadiness = "documentSymbol"\n')
            prof = load_profile(p)
            self.assertEqual(prof.name, "custom")
            self.assertEqual(prof.build_cmd(), ["custom-lsp", "--stdio"])


class TestAssertionsAndReport(unittest.TestCase):
    def test_tiered_verdicts(self) -> None:
        with tempfile.TemporaryDirectory(prefix="lsp-assert-") as td:
            app = os.path.join(td, "src", "app.cr")
            os.makedirs(os.path.dirname(app), exist_ok=True)
            with open(app, "w", encoding="utf-8") as f:
                f.write("x = 1\n")

            fake = FakeClient(
                caps={"hoverProvider": True, "completionProvider": True},
                responses={
                    "textDocument/hover": {"jsonrpc": "2.0", "id": 1, "result": {"contents": {"value": "x : Float64"}}},
                    "textDocument/completion": {"jsonrpc": "2.0", "id": 2, "result": [{"label": "abs()"}, {"label": "to_s"}]},
                },
            )
            sess = SuiteSession(fake, td, server_name="test-srv")
            sess.texts["src/app.cr"] = "x = 1\n"

            # Stage 0 UNSUPPORTED
            r0 = sess.check_definition("def unsupported", "src/app.cr", (0, 0), expect_line=1)
            self.assertEqual(r0.status, UNSUPPORTED)

            # Stage 2 UNSURE (non-empty hover that didn't match expected type)
            r1 = sess.check_hover("hover mismatch", "src/app.cr", (0, 0), expect_type="Int32")
            self.assertEqual(r1.status, UNSURE)
            self.assertIsNotNone(r1.unsure_context)

            # Stage 1 PASS with completion label normalization (`abs()` -> `abs`)
            r2 = sess.check_completion("comp norm", "src/app.cr", (0, 0), expect_includes=["abs", "to_s"])
            self.assertEqual(r2.status, PASS)

            # Strict mode converts UNSURE -> FAIL
            strict_sess = SuiteSession(fake, td, server_name="test-srv", strict_unsure=True)
            strict_sess.texts["src/app.cr"] = "x = 1\n"
            r3 = strict_sess.check_hover("strict hover", "src/app.cr", (0, 0), expect_type="Int32")
            self.assertEqual(r3.status, FAIL)

    def test_protocol_fail_and_error(self) -> None:
        with tempfile.TemporaryDirectory(prefix="lsp-assert-err-") as td:
            fake = FakeClient(
                caps={"hoverProvider": True, "definitionProvider": True},
                responses={
                    "textDocument/hover": {"jsonrpc": "2.0", "id": 1, "error": {"code": -32603, "message": "boom"}},
                    "textDocument/definition": {"jsonrpc": "2.0", "id": 2, "result": "not-a-location"},
                },
            )
            sess = SuiteSession(fake, td, server_name="test-srv")
            self.assertEqual(sess.check_hover("err", "src/app.cr", (0, 0)).status, ERROR)
            self.assertEqual(sess.check_definition("bad", "src/app.cr", (0, 0)).status, PROTOCOL_FAIL)

    def test_report_markdown_and_compare(self) -> None:
        rep_a = {
            "servers": [
                {
                    "name": "clear-ls",
                    "elapsed_s": 1.2,
                    "summary": summarize_records([{"status": PASS}, {"status": FAIL}]),
                    "suites": [
                        {
                            "name": "smoke",
                            "checks": [
                                {"name": "c1", "status": PASS},
                                {"name": "c2", "status": FAIL},
                            ],
                        }
                    ],
                }
            ]
        }
        rep_b = {
            "servers": [
                {
                    "name": "clear-ls",
                    "elapsed_s": 1.1,
                    "summary": summarize_records([{"status": FAIL}, {"status": PASS}]),
                    "suites": [
                        {
                            "name": "smoke",
                            "checks": [
                                {"name": "c1", "status": FAIL},
                                {"name": "c2", "status": PASS},
                            ],
                        }
                    ],
                }
            ]
        }
        md = format_markdown_table(rep_a)
        self.assertIn("| `clear-ls` |", md)
        with tempfile.TemporaryDirectory() as td:
            pa = os.path.join(td, "a.json")
            pb = os.path.join(td, "b.json")
            with open(pa, "w", encoding="utf-8") as f:
                json.dump(rep_a, f)
            with open(pb, "w", encoding="utf-8") as f:
                json.dump(rep_b, f)
            diff = compare_reports(pa, pb)
            self.assertIn("Regressions: 1", diff)
            self.assertIn("Improvements: 1", diff)


if __name__ == "__main__":
    unittest.main()
