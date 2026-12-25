from __future__ import annotations
"""Core portable Crystal LSP feature suites (migrated from tools/nvim/)."""
import os
import time

from lsp_suite.assertions import FAIL, PASS, SuiteSession
from lsp_suite.runner import SuiteSpec, register_suite


def _run_smoke(s: SuiteSession) -> None:
    f = "src/demo.cr"
    s.check_hover("hover titles", f, (11, 3), expect_type="Array(String)")
    s.check_hover("hover longest", f, (12, 3), expect_type="String?")
    s.check_hover("hover counts", f, (13, 3), expect_type="Hash(String, Int32)")
    s.check_hover("hover tag", f, (15, 25), expect_type="String")
    s.check_hover("hover line", f, (17, 3), expect_type="String?")
    s.check_hover("hover stripped", f, (19, 5), expect_type="String")
    s.check_hover("hover block arg i", f, s.pos_of(f, "i.title", line_1=12), expect_type="Item")
    s.check_hover("hover i.title", f, s.pos_of(f, "i.title", line_1=12, shift=2), expect_type="String")

    s.check_inlay_hints("inlay hints report", f, 0, 23, expect_contains=["String?"], expect_min_count=1)
    s.check_definition("definition line.strip", f, (19, 21), expect_file="string.cr")

    # Member completions on inferred receivers (line 21 is the blank scratch line).
    for prefix, expected in (
        ("titles.", ["size", "first"]),
        ("longest.", ["size"]),
        ("counts.", ["keys", "values"]),
        ("line.str", ["strip"]),
        ("items.first.", ["title", "tags"]),
        ("Item.", ["new"]),
        ("JSON::", ["Any", "PullParser"]),
        ("io.", ["gets", "puts"]),
        ("co", ["counts"]),
    ):
        s.set_line(f, 21, "  " + prefix)
        s.check_completion(
            f"complete {prefix}",
            f,
            (21, 2 + len(prefix)),
            expect_includes=expected,
        )

    # Glob require hover lists matched files.
    s.write_file("src/parts/a.cr", "")
    s.write_file("src/parts/b.cr", "")
    s.insert_line(f, 0, 'require "./parts/*"')
    s.check_hover(
        "hover glob require",
        f,
        (0, 11),
        expect_contains=["parts/a.cr", "parts/b.cr"],
    )


def _run_calls(s: SuiteSession) -> None:
    f = "src/demo.cr"
    s.check_hover("hover gets(10)", f, (14, 9), expect_contains=["gets"])
    s.check_hover("hover gets(value)", f, (15, 9), expect_contains=["gets"])
    s.check_definition("def gets(10) narrowed", f, (14, 9), expect_file="io.cr", expect_count=1)
    s.check_definition("def gets(value) overloads", f, (15, 9), expect_file="io.cr", expect_min_count=2)

    s.check_hover("hover c (Array(Float64))", f, (16, 3), expect_type="Array(Float64)")
    s.check_hover("hover d (Array(String))", f, (17, 3), expect_type="Array(String)")
    s.check_hover("hover total (Float64)", f, (18, 3), expect_type="Float64")

    s.check_call_hierarchy("outgoing calls of run", f, (13, 5), "outgoing", expect_names=["gets", "map"])
    s.check_signature_help("signatureHelp io.gets(", f, (19, 10), expect_contains=["gets"], expect_min_sigs=1)

    s.set_line(f, 19, "  io.gets('x', ")
    s.check_signature_help("signatureHelp io.gets('x', )", f, (19, 15), expect_contains=["gets"], expect_active_param=1)

    s.set_line(f, 19, "  io.gets(li")
    s.check_completion("named arg completion limit:", f, (19, 12), expect_includes=["limit:"])

    s.check_definition(
        "implementation Shape#area",
        f,
        (1, 16),
        method="textDocument/implementation",
        expect_file="src/demo.cr",
        expect_line=9,
    )


def _run_chains(s: SuiteSession) -> None:
    f = "src/c.cr"
    expected_locals = [
        ("names", "Array(String)"),
        ("maybe", "Array(String?)"),
        ("compact", "Array(String)"),
        ("cm", "Array(String)"),
        ("found", "Item?"),
        ("total", "Int32"),
        ("sum", "Int32"),
        ("sorted", "Array(Item)"),
        ("grouped", "Hash(String, Array(Item))"),
        ("first", "Item"),
        ("label", "String"),
        ("disc", "Int32"),
        ("hv", "Int32"),
        ("hq", "Int32?"),
        ("hk", "Array(String)"),
        ("hm", "Array(Int32)"),
        ("hs", "Hash(String, Int32)"),
        ("tf", "Int32"),
        ("ts", "String"),
        ("sel", "Array(Item)"),
        ("idx", "Int32?"),
        ("zipped", "Array(Tuple(String, Item))"),
        ("each_s", "Array(Array(Item))"),
        ("minb", "Item"),
        ("tally", "Hash(String, Int32)"),
        ("joined", "String"),
        ("uniq", "Array(String)"),
        ("flat", "Array(Int32)"),
        ("hash2", "Hash(String, Item)"),
        ("cnt", "Int32"),
        ("any", "Bool"),
        ("parts", "Array(String)"),
        ("ints", "Array(Int32)"),
    ]
    for name, typ in expected_locals:
        pos = s.pos_of(f, f"  {name} = ", shift=2)
        s.check_hover(f"hover {name}", f, pos, expect_type=typ)

    s.check_hover("hover def label return", f, (5, 7), expect_type="String")
    s.check_inlay_hints("inlay hints Item class", f, 0, 12, expect_contains=["String", "Int32"], expect_min_count=1)

    s.set_line(f, 46, "  items.map(&.label).first.")
    s.check_completion("complete chained &.label.first.", f, (46, 27), expect_includes=["size", "upcase"])

    s.set_line(f, 46, "  names = items.map(&.)")
    s.check_completion(
        "complete &. short block",
        f,
        (46, 22),
        expect_top_k=(["discounted", "label", "name", "price"], 6),
    )


def _run_workspace(s: SuiteSession) -> None:
    app = "src/app.cr"
    shapes = "src/shapes.cr"
    spec_file = "spec/shapes_spec.cr"
    script_file = "scripts/try.cr"

    s.check_references(
        "references sq.area",
        app,
        (7, 9),
        expect_exact_entries=[
            "scripts/try.cr:3",
            "spec/shapes_spec.cr:6",
            "src/app.cr:8",
            "src/shapes.cr:13",
        ],
    )
    s.check_references(
        "references Square",
        app,
        (6, 6),
        expect_entries=["src/app.cr:7", "src/shapes.cr:9"],
    )
    s.check_definition(
        "def Square excludes nested project",
        app,
        (6, 6),
        expect_file="src/shapes.cr",
        expect_line=9,
        expect_count=1,
    )

    s.open(shapes)
    s.check_call_hierarchy("incoming calls Shape#area", shapes, (1, 15), "incoming", expect_names=["area_of"])
    s.check_type_hierarchy("subtypes Shape", shapes, (0, 16), "subtypes", expect_names=["Circle", "Square"])
    s.check_definition("def @side", shapes, (13, 5), expect_file="src/shapes.cr", expect_line=10)
    s.check_rename(
        "rename @side -> @size",
        shapes,
        (13, 5),
        "@size",
        expect_files={"src/shapes.cr": 3},
        expect_applied_contains={"src/shapes.cr": ["def initialize(@size : Int32)", "@size * @size"]},
    )

    s.check_rename(
        "rename area -> size across workspace",
        app,
        (7, 9),
        "size",
        expect_files={
            "scripts/try.cr": 1,
            "spec/shapes_spec.cr": 1,
            "src/app.cr": 3,
            "src/shapes.cr": 3,
        },
    )
    s.check_prepare_rename("prepareRename stdlib puts refused", app, (7, 1), expect_allowed=False)

    # Concurrent hover while references runs, and $/cancelRequest.
    if s.client.supports("referencesProvider") and s.client.supports("hoverProvider"):
        ref_params = {**s.at(app, 7, 9), "context": {"includeDeclaration": True}}
        t0 = time.perf_counter()
        ref_id = s.client.send_request("textDocument/references", ref_params)
        hv_msg, hv_ms = s.client.request_raw("textDocument/hover", s.at(app, 6, 0))
        s.client.wait(ref_id, timeout=30.0)
        hv_ok = "result" in hv_msg and hv_msg["result"] is not None
        s.record(
            "hover during references",
            "textDocument/hover",
            PASS if hv_ok else FAIL,
            f"hover ok={hv_ok} ({hv_ms:.1f}ms, total {(time.perf_counter() - t0) * 1000:.1f}ms)",
            hv_ms,
        )

        # Cancel a references request; server must stay responsive after.
        cid = s.client.send_request("textDocument/references", {**s.at(app, 7, 15), "context": {"includeDeclaration": True}})
        s.client.cancel(cid)
        cmsg, _ = s.client.wait(cid, timeout=30.0)
        alive = "result" in cmsg or "error" in cmsg
        s.record(
            "cancel references keeps server healthy",
            "$/cancelRequest",
            PASS if alive else FAIL,
            f"response keys={sorted(cmsg.keys())}",
        )

    s.check_definition("def alias Shapes", shapes, (25, 20), expect_file="src/shapes.cr", expect_line=24)

    # Spec DSL
    s.open(spec_file)
    s.check_hover("spec hover describe", spec_file, (2, 1), expect_contains=["describe"])
    s.check_hover("spec hover it", spec_file, (3, 3), expect_contains=["it"])
    s.check_hover("spec hover eq", spec_file, (5, 19), expect_contains=["eq"])
    s.check_hover("spec hover sq", spec_file, (4, 5), expect_type="Square")
    s.check_definition("spec def eq", spec_file, (5, 19), expect_file="expectations.cr")
    s.insert_line(spec_file, 6, "    sq.area.should be_")
    s.check_completion("spec complete be_", spec_file, (6, 22), expect_includes=["be_true", "be_false"])

    # Code action: missing require in scripts/try.cr
    s.open(script_file)
    diag = {
        "range": {"start": {"line": 3, "character": 4}, "end": {"line": 3, "character": 10}},
        "severity": 1,
        "source": "crystal",
        "message": "undefined constant Widget",
    }
    s.check_code_actions(
        "codeAction add missing require",
        script_file,
        (3, 4),
        (3, 10),
        diagnostics=[diag],
        expect_title_contains=['require "../src/widget"'],
    )


def _run_ffi(s: SuiteSession) -> None:
    f = "src/demo.cr"
    s.check_hover("hover LibDemo.cos use", f, (16, 14), expect_type="Float64")
    s.check_hover("hover LibDemo.cos decl", f, (5, 7), expect_type="Float64")
    s.check_hover("hover LibC.strlen", f, (17, 17), expect_contains=["strlen"])
    s.check_hover("hover len (UInt64/LibC::SizeT)", f, (17, 3), expect_any_contains=["UInt64", "SizeT", "UInt32"])
    s.check_hover("hover raw Pointer(Void)", f, (18, 3), expect_type="Pointer(Void)")
    s.check_hover("hover Void", f, (18, 17), expect_contains=["Void"])
    s.check_hover("hover field setter y=", f, (20, 6), expect_type="Int32")
    s.check_hover("hover sizeof", f, (20, 10), expect_contains=["sizeof"])
    s.check_hover("hover $errno", f, (7, 4), expect_type="Int32")

    s.check_definition("def cos", f, (16, 14), expect_file="src/demo.cr", expect_line=6)
    s.check_definition("def strlen", f, (17, 17), expect_file="string.cr")
    s.check_references("references field y", f, (11, 4), expect_lines=[12, 21])

    # Typedef target methods & proc typedef call
    s.check_hover("hover typedef empty", f, (30, 3), expect_type="Bool")
    s.check_hover("hover typedef null?", f, (30, 12), expect_contains=["null?"])
    s.check_definition("def typedef null?", f, (30, 12), expect_file="pointer.cr")
    s.check_hover("hover proc typedef cb", f, (39, 3), expect_contains=["Cb"])
    s.check_hover("hover proc typedef call", f, (39, 6), expect_contains=["Void"])

    # Completions & signature help on last line (line 42: `x = 1`)
    s.set_line(f, 42, "LibDemo.")
    s.check_completion("complete LibDemo.", f, (42, 8), expect_includes=["cos", "errno", "printf"])
    s.set_line(f, 42, "LibC.strl")
    s.check_completion("complete LibC.strl", f, (42, 9), expect_includes=["strlen"])
    s.set_line(f, 42, 'LibDemo.printf("x", ')
    s.check_signature_help("signatureHelp printf", f, (42, 20), expect_contains=["printf", "Int32"])


register_suite(SuiteSpec("smoke", "smoke", _run_smoke, entry_file="src/demo.cr", tags=("portable", "core")))
register_suite(SuiteSpec("calls", "calls", _run_calls, entry_file="src/demo.cr", tags=("portable", "core")))
register_suite(SuiteSpec("chains", "chains", _run_chains, entry_file="src/c.cr", tags=("portable", "core")))
register_suite(SuiteSpec("workspace", "workspace", _run_workspace, entry_file="src/app.cr", tags=("portable", "core"), needs_log=True))
register_suite(SuiteSpec("ffi", "ffi", _run_ffi, entry_file="src/demo.cr", tags=("portable", "core")))
