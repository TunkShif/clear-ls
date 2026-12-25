"""42-method LSP 3.17 baseline conformance suite (baseline + post-edit unsaved changes).

Inspired by nobodywasishere/lsp-conformance (https://github.com/nobodywasishere/lsp-conformance).
"""
from lsp_client import uri_for
from lsp_suite.assertions import FAIL, PASS, SuiteSession
from lsp_suite.runner import SuiteSpec, register_suite


def _run_conformance_baseline(s: SuiteSession) -> None:
    app = "src/app.cr"
    user_file = "src/models/user.cr"
    shapes_file = "src/shapes.cr"
    fmt_file = "src/format_me.cr"

    # --- 1. Lifecycle & Synchronization ---
    init_ok = isinstance(s.client.init_result, dict) and isinstance(s.client.server_capabilities, dict)
    s.record(
        "initialize returns capabilities",
        "initialize",
        PASS if init_ok else FAIL,
        f"{len(s.client.server_capabilities)} capability keys",
    )
    s.record("initialized notification accepted", "initialized", PASS, "sent")
    s.record("didOpen src/app.cr", "textDocument/didOpen", PASS, app)

    # --- 2. Navigation (6 methods) ---
    s.check_definition("definition Models::User", app, s.pos_of(app, "User.new", line_1=11), expect_file=user_file, expect_line=4)
    s.check_definition("definition user.greet", app, s.pos_of(app, "greet(", line_1=13), expect_file=user_file, expect_line=14)
    s.check_definition(
        "declaration describe_shape",
        app,
        s.pos_of(app, "describe_shape(first)", line_1=16),
        method="textDocument/declaration",
        expect_file=app,
        expect_line=6,
    )
    s.check_definition(
        "typeDefinition user",
        app,
        s.pos_of(app, "user = ", line_1=11),
        method="textDocument/typeDefinition",
        expect_file=user_file,
        expect_line=4,
    )
    s.open(shapes_file)
    s.check_definition(
        "implementation Shape#area",
        shapes_file,
        s.pos_of(shapes_file, "area : Int32", line_1=3),
        method="textDocument/implementation",
        expect_file=shapes_file,
        expect_min_count=2,
    )
    s.check_references(
        "references Shape#area",
        app,
        s.pos_of(app, "s.area", line_1=7, shift=2),
        expect_entries=[f"{app}:7", f"{shapes_file}:3", f"{shapes_file}:6"],
    )
    s.check_highlights("documentHighlight user", app, s.pos_of(app, "user = ", line_1=11), expect_lines=[11, 13, 17])

    # --- 3. Information & Types (7 methods) ---
    s.check_hover("hover user (User)", app, s.pos_of(app, "user = ", line_1=11), expect_type="Demo::Models::User")
    s.check_hover("hover msg (String)", app, s.pos_of(app, "msg = ", line_1=13), expect_type="String")
    s.check_hover("hover ROLE (Symbol)", app, s.pos_of(app, "ROLE", line_1=12), expect_type="Symbol")
    s.check_signature_help("signatureHelp user.greet", app, s.pos_of(app, '"Hello"', line_1=13), expect_contains=["greet"], expect_active_param=0)
    s.check_inlay_hints("inlayHint src/app.cr", app, 9, 19, expect_min_count=1)
    s.check_optional_method("inlayHint/resolve probe", "inlayHint/resolve", {"position": {"line": 10, "character": 8}, "label": ": User"})
    s.check_document_symbols("documentSymbol src/app.cr", app, expect_names=["Demo", "describe_shape", "run"])
    s.check_workspace_symbol("workspace/symbol User", "User", expect_names=["User"])
    s.check_optional_method("workspaceSymbol/resolve probe", "workspaceSymbol/resolve", {"name": "User", "kind": 5})

    # --- 4. Completion (2 methods) ---
    s.set_line(app, 17, "    user.")
    s.check_completion("completion user.", app, (17, 9), expect_includes=["name", "age", "greet"])
    s.set_line(app, 17, "    # scratch line for completion/signature probes")
    s.check_optional_method("completionItem/resolve probe", "completionItem/resolve", {"label": "greet"})

    # --- 5. Hierarchy (6 methods) ---
    s.check_call_hierarchy("callHierarchy outgoing run", app, s.pos_of(app, "self.run", line_1=10, shift=5), "outgoing", expect_names=["greet", "describe_shape"])
    s.check_call_hierarchy("callHierarchy incoming describe_shape", app, s.pos_of(app, "self.describe_shape", line_1=6, shift=5), "incoming", expect_names=["run"])
    s.check_type_hierarchy("typeHierarchy subtypes Shape", shapes_file, s.pos_of(shapes_file, "class Shape", line_1=2, shift=6), "subtypes", expect_names=["Circle", "Square"])
    s.check_type_hierarchy("typeHierarchy supertypes Square", shapes_file, s.pos_of(shapes_file, "class Square", line_1=10, shift=6), "supertypes", expect_names=["Shape"])

    # --- 6. Refactoring, Actions & Formatting (7 methods) ---
    s.check_prepare_rename("prepareRename local msg", app, s.pos_of(app, "msg = ", line_1=13), expect_allowed=True, expect_placeholder="msg")
    s.check_rename(
        "rename local msg -> greeting",
        app,
        s.pos_of(app, "msg = ", line_1=13),
        "greeting",
        expect_min_edits=2,
        expect_applied_contains={app: ["greeting = user.greet", "#{greeting}"]},
    )
    # Protocol-only probe for `textDocument/codeAction` (no server-specific
    # refactoring title asserted; code-action UX belongs in spec/ and tools/nvim/).
    s.check_code_actions(
        "codeAction protocol probe",
        app,
        s.pos_of(app, "user.greet", line_1=13),
        s.pos_of(app, "user.greet", line_1=13),
    )
    s.check_optional_method("codeAction/resolve probe", "codeAction/resolve", {"title": "Convert"})

    s.open(fmt_file)
    s.check_formatting("formatting src/format_me.cr", fmt_file, expect_contains=["x = 1", "def fmt_b(y)"])
    s.check_range_formatting(
        "rangeFormatting line 2 only",
        fmt_file,
        1,
        2,
        expect_line_eq={2: "  x = 1", 6: "def fmt_b( y )"},
    )
    s.check_optional_method(
        "onTypeFormatting probe",
        "textDocument/onTypeFormatting",
        {**s.at(fmt_file, 1, 8), "ch": "\n", "options": {"tabSize": 2, "insertSpaces": True}},
    )

    # --- 7. Semantic Tokens, Links & Structure (7 methods) ---
    s.check_semantic_tokens("semanticTokens/full src/app.cr", app, expect_min_tokens=20)
    s.check_semantic_tokens_range("semanticTokens/range src/app.cr", app, 9, 19, expect_min_tokens=10)
    s.check_optional_method(
        "semanticTokens/full/delta probe",
        "textDocument/semanticTokens/full/delta",
        {"textDocument": {"uri": uri_for(s.abs_path(app))}, "previousResultId": "0"},
    )
    s.check_document_links("documentLink requires", app, expect_targets=[user_file, shapes_file])
    s.check_optional_method(
        "documentLink/resolve probe",
        "documentLink/resolve",
        {"range": {"start": {"line": 0, "character": 8}, "end": {"line": 0, "character": 23}}},
    )
    s.check_folding_range("foldingRange src/app.cr", app, expect_min_count=2)
    s.check_selection_range("selectionRange src/app.cr", app, [s.pos_of(app, "user.greet", line_1=13, shift=5)], expect_min_depth=2)

    # --- 8. Optional LSP 3.17 Extras (clean UNSUPPORTED unless advertised) ---
    td = {"textDocument": {"uri": uri_for(s.abs_path(app))}}
    s.check_optional_method("codeLens probe", "textDocument/codeLens", td)
    s.check_optional_method("linkedEditingRange probe", "textDocument/linkedEditingRange", s.at(app, 10, 5))
    s.check_optional_method(
        "inlineValue probe",
        "textDocument/inlineValue",
        {**td, "range": {"start": {"line": 9, "character": 0}, "end": {"line": 18, "character": 0}}, "context": {"frameId": 0, "stoppedLocation": {"start": {"line": 13, "character": 0}, "end": {"line": 13, "character": 0}}}},
    )
    s.check_optional_method("moniker probe", "textDocument/moniker", s.at(app, 10, 5))
    s.check_optional_method("pull diagnostic probe", "textDocument/diagnostic", td)

    # --- 9. Post-Edit / Unsaved Changes Lifecycle (didChange incremental, didSave, didClose) ---
    # Incremental didChange replacing the scratch comment on line 18 with a new local `age_next = user.age + 1`.
    s.client.change_edits(
        s.abs_path(app),
        [
            {
                "range": {"start": {"line": 17, "character": 0}, "end": {"line": 18, "character": 0}},
                "text": "    age_next = user.age + 1\n",
            }
        ],
    )
    lines = s.read_text(app).splitlines()
    lines[17] = "    age_next = user.age + 1"
    s.texts[app] = "\n".join(lines) + "\n"
    s.record("incremental didChange accepted", "textDocument/didChange", PASS, "line 18 replaced")

    s.check_hover("post-edit hover unsaved age_next", app, (17, 5), expect_type="Int32")
    s.check_definition("post-edit def user.age", app, (17, 20), expect_file=user_file, expect_line=8)

    # Full didChange adding an unsaved method `def self.unsaved_ping : Bool`
    updated = s.read_text(app).replace(
        "end\n\nDemo.run",
        "  def self.unsaved_ping : Bool\n    true\n  end\nend\n\nDemo.run",
    )
    s.client.change(s.abs_path(app), updated)
    s.texts[app] = updated
    s.check_document_symbols("post-edit documentSymbol sees unsaved_ping", app, expect_names=["unsaved_ping"])

    # didSave + didClose keep server responsive
    s.client.save(s.abs_path(fmt_file), text=s.read_text(fmt_file))
    s.record("didSave accepted", "textDocument/didSave", PASS, fmt_file)
    s.client.close_doc(s.abs_path(fmt_file))
    s.record("didClose accepted", "textDocument/didClose", PASS, fmt_file)
    s.check_hover("server stays responsive after didClose", app, (10, 5), expect_type="Demo::Models::User")


register_suite(
    SuiteSpec(
        "conformance",
        "conformance",
        _run_conformance_baseline,
        entry_file="src/app.cr",
        tags=("portable", "conformance"),
    )
)
