"""Deterministic protocol audit suite: comments/strings/EOF, UTF-16, broken syntax, cancel races.

Inspired by marmenlind/marmennill-lsp-bench (https://github.com/marmenlind/marmennill-lsp-bench).
"""
from lsp_client import apply_text_edits, extract_workspace_edits, uri_for
from lsp_suite.assertions import ERROR, FAIL, METHOD_CAPABILITY, PASS, PROTOCOL_FAIL, SuiteSession
from lsp_suite.audit import POS_AUDIT_METHODS, utf16_col, validate_response_invariants
from lsp_suite.runner import SuiteSpec, register_suite


def _probe_safe_positions(
    s: SuiteSession,
    check_name: str,
    rel_path: str,
    positions: list[tuple[str, int, int]],
) -> None:
    """Runs all supported positional LSP methods across edge positions and checks invariants."""
    methods = [m for m in POS_AUDIT_METHODS if s.client.supports(METHOD_CAPABILITY[m])]
    bad: list[str] = []
    checked = 0
    for label, ln, ch in positions:
        for m in methods:
            checked += 1
            try:
                msg, _ = s.client.request_raw(m, s.at(rel_path, ln, ch), timeout=15.0)
            except (TimeoutError, EOFError) as exc:
                bad.append(f"{m}@{label}: {exc}")
                continue
            if "error" in msg:
                if msg["error"].get("code") == -32603:
                    bad.append(f"{m}@{label}: -32603 {msg['error'].get('message', '')[:60]}")
                continue
            if err := validate_response_invariants(m, msg.get("result")):
                bad.append(f"{m}@{label}: {err}")

    if bad:
        s.record(check_name, "audit/invariants", PROTOCOL_FAIL, "; ".join(bad[:4]))
    else:
        s.record(check_name, "audit/invariants", PASS, f"{checked} requests across {len(positions)} positions clean")


def _run_audit_protocol(s: SuiteSession) -> None:
    app = "src/app.cr"
    lines = s.read_text(app).splitlines()

    # 1. Comments, string literals, heredocs, blank line, EOF, and past-EOL positions.
    _probe_safe_positions(
        s,
        "audit comments/strings/heredoc/EOF/past-EOL",
        app,
        [
            ("comment", 0, 18),
            ("blank", 1, 0),
            ("string", 21, 15),
            ("heredoc", 23, 6),
            ("eof", len(lines) - 1, len(lines[-1])),
            ("past-eol", 20, 200),
            ("past-eof", len(lines) + 5, 10),
        ],
    )

    # 2. UTF-16 / multibyte Unicode offset correctness (`café 中文 😀`).
    uni_line_0 = 14  # 1-based line 15: `  tag = "café 中文 😀"; size_val = tag.size`
    uni_line = lines[uni_line_0]
    tag_decl_u16 = utf16_col(uni_line, uni_line.index("tag ="))
    size_val_u16 = utf16_col(uni_line, uni_line.index("size_val"))
    tag_use_u16 = utf16_col(uni_line, uni_line.index("tag.size"))

    s.check_hover("utf16 hover size_val after emoji", app, (uni_line_0, size_val_u16), expect_type="Int32")
    s.check_hover("utf16 hover tag after emoji", app, (uni_line_0, tag_use_u16), expect_type="String")
    s.check_definition("utf16 def tag after emoji", app, (uni_line_0, tag_use_u16), expect_file=app, expect_line=15)
    s.check_highlights("utf16 highlights tag", app, (uni_line_0, tag_decl_u16), expect_lines=[15, 17])

    # Rename `tag` -> `badge` must keep the UTF-8/UTF-16 string `"café 中文 😀"` untouched.
    if s.client.supports("renameProvider"):
        msg, ms = s.client.request_raw(
            "textDocument/rename",
            {**s.at(app, uni_line_0, tag_use_u16), "newName": "badge"},
            timeout=15.0,
        )
        if "error" in msg or not isinstance(msg.get("result"), dict):
            s.record("utf16 rename preserves multibyte text", "textDocument/rename", FAIL, f"rename failed: {msg!r}"[:120], ms)
        else:
            edits = extract_workspace_edits(msg["result"]).get(uri_for(s.abs_path(app)), [])
            applied = apply_text_edits(s.read_text(app), edits)
            expected_line = '  badge = "café 中文 😀"; size_val = badge.size'
            ok = expected_line in applied and "size_val + badge.bytesize" in applied
            s.record(
                "utf16 rename preserves multibyte text",
                "textDocument/rename",
                PASS if ok else FAIL,
                expected_line if ok else f"got line: {applied.splitlines()[uni_line_0]!r}",
                ms,
            )

    # 2b. Extended UTF-16 check with combining mark + ZWJ emoji (`👩‍🔬`, 5 UTF-16 units) + subscript.
    zwj_line_0 = 35  # 1-based line 36: `  formula = "e\u0301 + 👩‍🔬 + H₂O"; gcount = formula.grapheme_size`
    zwj_line = lines[zwj_line_0]
    gcount_u16 = utf16_col(zwj_line, zwj_line.index("gcount"))
    formula_use_u16 = utf16_col(zwj_line, zwj_line.index("formula.grapheme_size"))

    s.check_hover("utf16 hover gcount after ZWJ emoji", app, (zwj_line_0, gcount_u16), expect_type="Int32")
    s.check_hover("utf16 hover formula after ZWJ emoji", app, (zwj_line_0, formula_use_u16), expect_type="String")
    s.check_definition("utf16 def formula after ZWJ emoji", app, (zwj_line_0, formula_use_u16), expect_file=app, expect_line=36)

    # 3. Broken-syntax recovery torture across 7 realistic mid-typing edits.
    scratch_line = 26  # `# scratch line for broken syntax and rapid edits`
    orig_scratch = lines[scratch_line]
    broken_fragments = [
        ("dot-incomplete", "  item."),
        ("def-incomplete", "  def broken(a :"),
        ("unclosed-if", "  if true"),
        ("unclosed-block", "  xs.map { |"),
        ("unclosed-array", "  arr = [1,"),
        ("incomplete-hash", "  h = {} of String =>"),
        ("unclosed-string", '  s = "unterminated'),
    ]
    recovery_bad: list[str] = []
    doc_methods = [
        m
        for m in ("textDocument/documentSymbol", "textDocument/semanticTokens/full", "textDocument/foldingRange")
        if s.client.supports(METHOD_CAPABILITY[m])
    ]
    td = {"textDocument": {"uri": uri_for(s.abs_path(app))}}
    for label, frag in broken_fragments:
        s.set_line(app, scratch_line, frag)
        for dm in doc_methods:
            try:
                msg, _ = s.client.request_raw(dm, td, timeout=15.0)
                if "error" in msg and msg["error"].get("code") == -32603:
                    recovery_bad.append(f"{label}/{dm}: -32603")
                elif "result" in msg and (err := validate_response_invariants(dm, msg["result"])):
                    recovery_bad.append(f"{label}/{dm}: {err}")
            except (TimeoutError, EOFError) as exc:
                recovery_bad.append(f"{label}/{dm}: {exc}")
        if s.client.supports("hoverProvider"):
            try:
                hmsg, _ = s.client.request_raw("textDocument/hover", s.at(app, 20, 3), timeout=15.0)
                if "error" in hmsg and hmsg["error"].get("code") == -32603:
                    recovery_bad.append(f"{label}/hover: -32603")
            except (TimeoutError, EOFError) as exc:
                recovery_bad.append(f"{label}/hover: {exc}")

    # Restore valid line and verify full semantic recovery.
    s.set_line(app, scratch_line, orig_scratch)
    s.record(
        "broken-syntax recovery (7 mid-typing cases)",
        "audit/recovery",
        PASS if not recovery_bad else ERROR,
        f"all {len(broken_fragments)} fragments survived with valid invariants" if not recovery_bad else "; ".join(recovery_bad[:4]),
    )
    s.check_hover("post-recovery hover item", app, (20, 3), expect_type="AuditItem")
    s.check_definition("post-recovery def item.label", app, (27, 10), expect_file=app, expect_line=9)

    # 4. Rapid incremental didChange burst + $/cancelRequest race.
    cancel_errors: list[str] = []
    for i in range(8):
        val = f'"{i}"' if i % 2 == 0 else str(i)
        s.set_line(app, scratch_line, f"  rapid_v = {val}")
        if s.client.supports("referencesProvider"):
            rid = s.client.send_request(
                "textDocument/references",
                {**s.at(app, 2, 7), "context": {"includeDeclaration": True}},
            )
            s.client.cancel(rid)
            try:
                cmsg, _ = s.client.wait(rid, timeout=15.0)
                if "error" in cmsg and cmsg["error"].get("code") == -32603:
                    cancel_errors.append(f"iter {i}: -32603")
            except (TimeoutError, EOFError) as exc:
                cancel_errors.append(f"iter {i}: {exc}")

    # Final edit is i=7 (odd -> Int32).
    s.record(
        "rapid edits + $/cancelRequest burst (8x)",
        "$/cancelRequest",
        PASS if not cancel_errors else ERROR,
        "8 rapid edit+cancel cycles clean" if not cancel_errors else "; ".join(cancel_errors[:4]),
    )
    s.check_hover("fresh hover after rapid edit+cancel burst", app, (scratch_line, 3), expect_type="Int32")


register_suite(
    SuiteSpec(
        "audit_protocol",
        "conformance_audit",
        _run_audit_protocol,
        entry_file="src/app.cr",
        tags=("portable", "conformance", "audit"),
    )
)
