from __future__ import annotations
"""Declarative registry of all `clear-ls` showcase scenarios.

Each scenario queries a real `clear-ls lsp` session (via `ShowcaseSession`) and
renders its PNG or animated GIF via `renderer.py`.

To add a new showcase card:
1. Add or reuse a fixture file under `tools/showcase/fixtures/src/`.
2. Define a function decorated with `@scenario(id=..., output=..., title=...)`.
3. Run `make showcase SHOWCASE_ONLY=<id>` (or `python3 tools/showcase/generate.py --only <id>`).
"""

import html
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

from lsp_export import ShowcaseSession
from renderer import (
    build_window_html,
    highlight_crystal,
    render_gif,
    render_hover_markdown,
    render_png,
)

FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"
DIAG_FIXTURE_DIR = FIXTURES_DIR / "diagnostics_proj"


@dataclass
class Scenario:
    id: str
    output: str
    title: str
    needs_compiler: bool
    fn: Callable[[ShowcaseSession, Path], str]


SCENARIOS: dict[str, Scenario] = {}


def scenario(id: str, output: str, title: str, needs_compiler: bool = False):
    def deco(fn: Callable[[ShowcaseSession, Path], str]):
        SCENARIOS[id] = Scenario(
            id=id, output=output, title=title, needs_compiler=needs_compiler, fn=fn
        )
        return fn

    return deco


def _hints_map(hints: list[dict]) -> dict[int, list[tuple[int, str]]]:
    m: dict[int, list[tuple[int, str]]] = {}
    for h in hints:
        lbl = h.get("label", "")
        if isinstance(lbl, list):
            lbl = "".join(p.get("value", "") if isinstance(p, dict) else str(p) for p in lbl)
        pos = h["position"]
        m.setdefault(pos["line"], []).append((pos["character"], lbl))
    return m


def _comp_popup_html(items: list[dict], top: int, left: int, selected: int = 0) -> str:
    kind_map = {
        15: ("SNIP", "kind-snip"),
        2: ("METH", "kind-fn"),
        3: ("FN", "kind-fn"),
        6: ("VAR", "kind-var"),
        5: ("FLD", "kind-var"),
        14: ("KW", "kind-kw"),
        7: ("CLS", "kind-fn"),
        9: ("MOD", "kind-kw"),
    }
    rows = []
    for i, item in enumerate(items):
        klabel, kcls = kind_map.get(item.get("kind"), ("ITEM", "kind-kw"))
        sel = " selected" if i == selected else ""
        det = html.escape(item.get("detail") or "")
        rows.append(
            f'<div class="comp-row{sel}">'
            f'<span class="comp-kind {kcls}">{klabel}</span>'
            f'<span class="comp-label">{html.escape(item["label"])}</span>'
            f'<span class="comp-detail">{det}</span>'
            f"</div>"
        )
    return f'<div class="comp-popup" style="top: {top}px; left: {left}px;">{"".join(rows)}</div>'


def _find_pos(text: str, needle: str, offset: int = 0) -> tuple[int, int]:
    idx = text.index(needle) + offset
    before = text[:idx]
    return before.count("\n"), idx - (before.rfind("\n") + 1)


def _apply_workspace_edit(text: str, edits: list[dict]) -> str:
    lines = text.splitlines(keepends=True)
    # Apply from bottom-right to top-left so offsets stay valid
    ordered = sorted(
        edits,
        key=lambda e: (e["range"]["start"]["line"], e["range"]["start"]["character"]),
        reverse=True,
    )
    for ed in ordered:
        s = ed["range"]["start"]
        e = ed["range"]["end"]
        prefix = lines[s["line"]][: s["character"]]
        suffix = lines[e["line"]][e["character"] :]
        lines[s["line"] : e["line"] + 1] = [prefix + ed["newText"] + suffix]
    return "".join(lines)


# ==============================================================================
# 1. Hover & Docs (:ditto:, :inherit:, constructor synthesis)
# ==============================================================================
@scenario("hover-docs", "hover-docs.png", "Hover & Crystal Doc Tags")
def run_hover_docs(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/hover_docs.cr"
    text = sess.open_file(rel)
    line, col = _find_pos(text, "store.lookup(1)", len("store."))
    hov = sess.hover(rel, line, col)
    md = hov["contents"]["value"] if hov else "(no hover)"
    card = f'<div class="hover-card" style="top: 295px; left: 270px;">{render_hover_markdown(md)}</div>'
    h = build_window_html(
        filename=rel,
        badge="Hover · :ditto: & Inherited Docs",
        lines=text.splitlines(),
        active_line=line,
        highlight_spans={line: (col, col + len("lookup"), "hover-target")},
        overlay_html=card,
        status_pos=f"Ln {line + 1}, Col {col + 1}",
        status_right=f"clear-ls {sess.version} · crystal",
    )
    out = out_dir / "hover-docs.png"
    render_png(h, out, width=820, height=780)
    return f"hover ok ({len(md)} chars)"


# ==============================================================================
# 2. Signature Help & Overload Resolution
# ==============================================================================
@scenario("signature-overloads", "signature-overloads.png", "Signature Help & Overloads")
def run_signature_overloads(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/signature_overloads.cr"
    text = sess.open_file(rel)
    line, col = _find_pos(text, "io.gets('x', ", len("io.gets('x', "))
    sig = sess.signature_help(rel, line, col)
    sigs = (sig or {}).get("signatures", [])
    act_sig = (sig or {}).get("activeSignature", 0)
    act_param = (sig or {}).get("activeParameter")
    chosen = sigs[act_sig] if sigs else {"label": "gets(...)", "parameters": []}
    label = chosen["label"]
    params = chosen.get("parameters", [])
    rendered_label = html.escape(label)
    if isinstance(act_param, int) and 0 <= act_param < len(params):
        plbl = params[act_param]["label"]
        if isinstance(plbl, list) and len(plbl) == 2:
            start, end = plbl
            if isinstance(start, int) and isinstance(end, int) and 0 <= start <= end <= len(label):
                rendered_label = (
                    html.escape(label[:start])
                    + f'<span class="sig-active">{html.escape(label[start:end])}</span>'
                    + html.escape(label[end:])
                )
        elif isinstance(plbl, str) and plbl in label:
            rendered_label = html.escape(label).replace(
                html.escape(plbl), f'<span class="sig-active">{html.escape(plbl)}</span>', 1
            )
    doc_txt = ""
    if isinstance(chosen.get("documentation"), dict):
        doc_txt = chosen["documentation"].get("value", "").splitlines()[0]
    card = (
        f'<div class="hover-card" style="top: 72px; left: 168px; max-width: 560px;">'
        f'<div class="sig-counter"><span>Signature Help (overload matched)</span><span>{act_sig + 1}/{max(1, len(sigs))}</span></div>'
        f'<div class="hover-sig">{rendered_label}</div>'
        f'{render_hover_markdown(doc_txt)}'
        f"</div>"
    )
    h = build_window_html(
        filename=rel,
        badge="Signature Help · Overload Filtering",
        lines=text.splitlines(),
        active_line=line,
        cursor=(line, col),
        overlay_html=card,
        mode="INSERT",
        status_pos=f"Ln {line + 1}, Col {col + 1}",
        status_right=f"clear-ls {sess.version} · crystal",
        extra_css=".editor { min-height: 225px; }",
    )
    out = out_dir / "signature-overloads.png"
    render_png(h, out, width=820, height=340)
    return f"{len(sigs)} narrowed overload(s), activeParam={act_param}"


# ==============================================================================
# 3. Go to Definition (Cross-file + Reopened Class Peek)
# ==============================================================================
@scenario("navigation-definition", "navigation-definition.png", "Go to Definition & Peek")
def run_navigation_definition(sess: ShowcaseSession, out_dir: Path) -> str:
    sess.open_file("src/navigation_models.cr")
    rel = "src/navigation_app.cr"
    text = sess.open_file(rel)
    line, col = _find_pos(text, "user.badge", len("user."))
    defs = sess.definition(rel, line, col)
    peek_html = ""
    if defs:
        loc = defs[0]
        target_rel = sess.rel_of_uri(loc["uri"])
        target_line = loc["range"]["start"]["line"]
        target_lines = Path(loc["uri"].replace("file://", "")).read_text().splitlines()
        start = max(0, target_line - 2)
        end = min(len(target_lines), target_line + 4)
        snippet = []
        for idx in range(start, end):
            mark = "→" if idx == target_line else " "
            snippet.append(f"{mark} {idx + 1:>2}  {highlight_crystal(target_lines[idx])}")
        peek_html = (
            f'<div class="panel">'
            f'<div class="panel-header"><span>Definition · {html.escape(target_rel)}:{target_line + 1}</span><span>reopened class</span></div>'
            f'<div class="panel-body">{"<br>".join(snippet)}</div>'
            f"</div>"
        )
    h = build_window_html(
        filename=rel,
        badge="Go to Definition · Reopened Class",
        lines=text.splitlines(),
        active_line=line,
        highlight_spans={line: (col, col + len("badge"), "hover-target")},
        panel_after_line=(line, peek_html),
        status_pos=f"Ln {line + 1}, Col {col + 1}",
        status_right=f"clear-ls {sess.version} · crystal",
    )
    out = out_dir / "navigation-definition.png"
    render_png(h, out, width=820, height=720)
    return f"{len(defs)} definition target(s)"


# ==============================================================================
# 4. Find References (Cross-file panel)
# ==============================================================================
@scenario("navigation-references", "navigation-references.png", "Find References")
def run_navigation_references(sess: ShowcaseSession, out_dir: Path) -> str:
    sess.open_file("src/navigation_models.cr")
    rel = "src/navigation_app.cr"
    text = sess.open_file(rel)
    line, col = _find_pos(text, "user.badge", len("user."))
    refs = sess.references(rel, line, col)
    rows = []
    for r in refs:
        trel = sess.rel_of_uri(r["uri"])
        tline = r["range"]["start"]["line"]
        tcol = r["range"]["start"]["character"]
        src_line = Path(r["uri"].replace("file://", "")).read_text().splitlines()[tline].strip()
        rows.append(
            f'<div class="ref-row">'
            f'<span class="ref-loc">{html.escape(trel)}:{tline + 1}:{tcol + 1}</span>'
            f'<span class="ref-code">{highlight_crystal(src_line)}</span>'
            f"</div>"
        )
    panel = (
        f'<div class="panel">'
        f'<div class="panel-header"><span>References · NavDemo::User#badge</span><span>{len(refs)} matches</span></div>'
        f'<div class="panel-body">{"".join(rows)}</div>'
        f"</div>"
    )
    h = build_window_html(
        filename=rel,
        badge="Find References · Identity-Based",
        lines=text.splitlines(),
        active_line=line,
        highlight_spans={line: (col, col + len("badge"), "hover-target")},
        panel_after_line=(line, panel),
        status_pos=f"Ln {line + 1}, Col {col + 1}",
        status_right=f"clear-ls {sess.version} · crystal",
    )
    out = out_dir / "navigation-references.png"
    render_png(h, out, width=820, height=540)
    return f"{len(refs)} reference(s)"


# ==============================================================================
# 5. Basic Completion (Chained Receiver Inference)
# ==============================================================================
@scenario("completion-basic", "completion-basic.png", "Receiver Completion")
def run_completion_basic(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/completion_basic.cr"
    text = sess.open_file(rel)
    line, col = _find_pos(text, "first_title.st", len("first_title.st"))
    items = sess.completion(rel, line, col)
    hints = _hints_map(sess.inlay_hints(rel))
    popup = _comp_popup_html(items[:6], top=196, left=168, selected=0)
    h = build_window_html(
        filename=rel,
        badge="Completion · Inferred Receiver",
        lines=text.splitlines(),
        hints_by_line=hints,
        active_line=line,
        cursor=(line, col),
        overlay_html=popup,
        mode="INSERT",
        status_pos=f"Ln {line + 1}, Col {col + 1}",
        status_right=f"clear-ls {sess.version} · {len(items)} items",
        extra_css=".editor { min-height: 390px; }",
    )
    out = out_dir / "completion-basic.png"
    render_png(h, out, width=820, height=510)
    return f"{len(items)} completion item(s)"


# ==============================================================================
# 6. `do` Block Snippet Completion (Animated GIF)
# ==============================================================================
@scenario("completion-do-snippet", "completion-do-snippet.gif", "do Block Snippet Completion")
def run_completion_do(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/completion_do.cr"
    text = sess.open_file(rel)
    line, col = _find_pos(text, "tasks.each_with_index d", len("tasks.each_with_index d"))
    items = sess.completion(rel, line, col)
    popup = _comp_popup_html(items[:5], top=200, left=224, selected=0)

    base = text.splitlines()[:-1]
    expanded = "\n".join(
        base + ["tasks.each_with_index do |e, i|", '  puts "#{i}: #{e.title}"', "end"]
    ) + "\n"
    hints_before = _hints_map(sess.inlay_hints(rel))
    sess.change_file(rel, expanded)
    hints_after = _hints_map(sess.inlay_hints(rel))
    # Restore original for subsequent scenarios
    sess.change_file(rel, text)

    frames_spec = [
        (base + ["tasks.each_with_index", "", ""], 7, 21, hints_before, "", "typing…", 600),
        (base + ["tasks.each_with_index ", "", ""], 7, 22, hints_before, "", "typing…", 260),
        (base + ["tasks.each_with_index d", "", ""], 7, 23, hints_before, popup, "completion: do |elem, i| ... end", 1500),
        (base + ["tasks.each_with_index do |e, i|", "  ", "end"], 8, 2, hints_after, "", "snippet expanded · live inlay hints", 950),
        (base + ["tasks.each_with_index do |e, i|", '  puts "#{i}: ', "end"], 8, 14, hints_after, "", "typing…", 260),
        (base + ["tasks.each_with_index do |e, i|", '  puts "#{i}: #{e.title}"', "end"], 8, 25, hints_after, "", f"clear-ls {sess.version} · crystal", 1900),
    ]
    frames = []
    for flines, aline, ccol, hmap, overlay, status_r, dur in frames_spec:
        frames.append(
            (
                build_window_html(
                    filename=rel,
                    badge="Completion · do Block Snippet",
                    lines=flines,
                    hints_by_line=hmap,
                    active_line=aline,
                    cursor=(aline, ccol),
                    overlay_html=overlay,
                    mode="INSERT",
                    status_pos=f"Ln {aline + 1}, Col {ccol + 1}",
                    status_right=status_r,
                    extra_css=".editor { min-height: 392px; }",
                ),
                dur,
            )
        )
    out = out_dir / "completion-do-snippet.gif"
    render_gif(frames, out, width=820, height=498)
    return f"{len(frames)} frames"


# ==============================================================================
# 7. Exhaustive `case in` Snippet Completion (Animated GIF)
# ==============================================================================
@scenario("completion-case-snippet", "completion-case-snippet.gif", "Exhaustive case Snippet")
def run_completion_case(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/completion_case.cr"
    text = sess.open_file(rel)
    line, col = _find_pos(text, "  i\n", 3)
    items = sess.completion(rel, line, col)
    # Put the exhaustive `in ...` snippet first if present
    in_items = [it for it in items if it["label"].startswith("in")] + [
        it for it in items if not it["label"].startswith("in")
    ]
    popup = _comp_popup_html(in_items[:4], top=216, left=92, selected=0)

    before_lines = text.splitlines()
    expanded_lines = [
        "enum Status",
        "  Pending",
        "  Running",
        "  Done",
        "end",
        "",
        "def describe(status : Status)",
        "  case status",
        "  in .pending?",
        '    "waiting"',
        "  in .running?",
        '    "active"',
        "  in .done?",
        '    "complete"',
        "  end",
        "end",
    ]
    empty_branches = [
        "enum Status",
        "  Pending",
        "  Running",
        "  Done",
        "end",
        "",
        "def describe(status : Status)",
        "  case status",
        "  in .pending?",
        "    ",
        "  in .running?",
        "    ",
        "  in .done?",
        "    ",
        "  end",
        "end",
    ]
    frames_spec = [
        (before_lines + [""] * 5, line, 2, "", "typing…", 550),
        (before_lines + [""] * 5, line, 3, popup, "exhaustive case: 3 missing branches", 1600),
        (empty_branches, 9, 4, "", "inserted all Status enum branches", 1000),
        (expanded_lines, 13, 14, "", f"clear-ls {sess.version} · crystal", 1800),
    ]
    frames = [
        (
            build_window_html(
                filename=rel,
                badge="Completion · Exhaustive case Branches",
                lines=flines,
                active_line=aline,
                cursor=(aline, ccol),
                overlay_html=ov,
                mode="INSERT",
                status_pos=f"Ln {aline + 1}, Col {ccol + 1}",
                status_right=sr,
                extra_css=".editor { min-height: 392px; }",
            ),
            dur,
        )
        for flines, aline, ccol, ov, sr, dur in frames_spec
    ]
    out = out_dir / "completion-case-snippet.gif"
    render_gif(frames, out, width=820, height=498)
    return f"{len(in_items)} items, {len(frames)} frames"


# ==============================================================================
# 8. Code Actions — Block Style Rewrite (Animated GIF)
# ==============================================================================
@scenario("code-action-block", "code-action-block.gif", "Code Action: Block Style Rewrite")
def run_code_action_block(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/code_actions.cr"
    text = sess.open_file(rel)
    line, col = _find_pos(text, "{ |n|")
    actions = sess.code_actions(rel, line, col)
    act = actions[0] if actions else {"title": "Convert to do ... end"}
    title = act["title"]
    after_text = text
    edits = (act.get("edit") or {}).get("changes", {}).get("file://" + sess.path_of(rel), [])
    if edits:
        after_text = _apply_workspace_edit(text, edits)

    menu = (
        f'<div class="comp-popup" style="top: 86px; left: 162px; width: 290px;">'
        f'<div class="comp-row selected">'
        f'<span class="comp-kind kind-act">ACT</span>'
        f'<span class="comp-label">{html.escape(title)}</span>'
        f"</div></div>"
    )
    before_lines = text.splitlines()
    after_lines = after_text.splitlines()
    pad = max(len(before_lines), len(after_lines))
    frames_spec = [
        (before_lines + [""] * (pad - len(before_lines)), line, col, "", "NORMAL", f"clear-ls {sess.version}", 700),
        (before_lines + [""] * (pad - len(before_lines)), line, col, menu, "NORMAL", "codeAction: rewrite block", 1500),
        (after_lines + [""] * (pad - len(after_lines)), line, col, "", "NORMAL", "applied: Convert to do ... end", 1900),
    ]
    frames = [
        (
            build_window_html(
                filename=rel,
                badge="Code Actions · { } ↔ do ... end",
                lines=flines,
                active_line=aline,
                cursor=(aline, ccol),
                overlay_html=ov,
                mode=mode,
                status_pos=f"Ln {aline + 1}, Col {ccol + 1}",
                status_right=sr,
                extra_css=".editor { min-height: 220px; }",
            ),
            dur,
        )
        for flines, aline, ccol, ov, mode, sr, dur in frames_spec
    ]
    out = out_dir / "code-action-block.gif"
    render_gif(frames, out, width=820, height=325)
    return f"action={title!r}"


# ==============================================================================
# 9. Refactors — Identity / Accessor Rename (Animated GIF)
# ==============================================================================
@scenario("refactor-rename", "refactor-rename.gif", "Identity-Based Accessor Rename")
def run_refactor_rename(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/rename_accessor.cr"
    text = sess.open_file(rel)
    line, col = _find_pos(text, "item.name =", len("item."))
    ws_edit = sess.rename(rel, line, col, "title")
    edits = (ws_edit or {}).get("changes", {}).get("file://" + sess.path_of(rel), [])
    after_text = _apply_workspace_edit(text, edits) if edits else text

    before_lines = text.splitlines()
    after_lines = after_text.splitlines()
    hl_before = {}
    hl_after = {}
    for ed in edits:
        l = ed["range"]["start"]["line"]
        c0 = ed["range"]["start"]["character"]
        c1 = ed["range"]["end"]["character"]
        hl_before[l] = (c0, c1, "rename-target")
        hl_after[l] = (c0, c0 + len(ed["newText"]), "rename-target")

    prompt1 = (
        '<div class="rename-box" style="top: 215px; left: 260px;">'
        '<span class="rename-lbl">Rename</span>'
        '<span class="rename-input">name<span class="cursor"></span></span>'
        "</div>"
    )
    prompt2 = (
        '<div class="rename-box" style="top: 215px; left: 260px;">'
        '<span class="rename-lbl">Rename</span>'
        '<span class="rename-input">title<span class="cursor"></span></span>'
        "</div>"
    )
    frames_spec = [
        (before_lines, line, {}, "", "NORMAL", f"clear-ls {sess.version}", 700),
        (before_lines, line, hl_before, prompt1, "RENAME", f"{len(edits)} linked sites (property + @ivar + setter + new)", 900),
        (before_lines, line, hl_before, prompt2, "RENAME", "name → title", 1200),
        (after_lines, line, hl_after, "", "NORMAL", f"renamed {len(edits)} occurrences cleanly", 2000),
    ]
    frames = [
        (
            build_window_html(
                filename=rel,
                badge="Refactors · Accessor Rename",
                lines=flines,
                active_line=aline,
                highlight_spans=hl,
                overlay_html=ov,
                mode=mode,
                status_pos=f"Ln {aline + 1}, Col {col + 1}",
                status_right=sr,
                extra_css=".editor { min-height: 335px; }",
            ),
            dur,
        )
        for flines, aline, hl, ov, mode, sr, dur in frames_spec
    ]
    out = out_dir / "refactor-rename.gif"
    render_gif(frames, out, width=820, height=440)
    return f"{len(edits)} rename edit(s)"


# ==============================================================================
# 10. Inlay Hints (Locals, Block Params, Return Types, Ivars, Alias Spelling)
# ==============================================================================
@scenario("inlay-hints", "inlay-hints.png", "Inlay Hints & Alias Spelling")
def run_inlay_hints(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/inlay_hints.cr"
    text = sess.open_file(rel)
    hints = sess.inlay_hints(rel)
    h = build_window_html(
        filename=rel,
        badge="Inlay Hints · Locals · Returns · Ivars · Aliases",
        lines=text.splitlines(),
        hints_by_line=_hints_map(hints),
        status_pos=f"{len(hints)} hints",
        status_right=f"clear-ls {sess.version} · crystal",
    )
    out = out_dir / "inlay-hints.png"
    render_png(h, out, width=820, height=540)
    return f"{len(hints)} inlay hint(s)"


# ==============================================================================
# 11. Diagnostics — Authoritative Real Compiler Check
# ==============================================================================
@scenario(
    "diagnostics-compiler",
    "diagnostics-compiler.png",
    "Compiler Diagnostics",
    needs_compiler=True,
)
def run_diagnostics_compiler(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/diagnostics_demo.cr"
    text = sess.open_file(rel)
    diags = sess.wait_diagnostics(rel, timeout=15.0)
    d = diags[0] if diags else {
        "range": {"start": {"line": 4, "character": 9}, "end": {"line": 4, "character": 31}},
        "message": "no overload matches 'double' with type String",
    }
    dline = d["range"]["start"]["line"]
    c0 = d["range"]["start"]["character"]
    c1 = max(c0 + 6, d["range"]["end"]["character"])
    msg = d.get("message", "").strip()
    panel = (
        f'<div class="panel diag-panel">'
        f'<div class="panel-header"><span>Error · crystal build --no-codegen</span><span>Ln {dline + 1}, Col {c0 + 1}</span></div>'
        f'<div class="panel-body">{html.escape(msg)}</div>'
        f"</div>"
    )
    h = build_window_html(
        filename=rel,
        badge="Diagnostics · Real Crystal Compiler",
        lines=text.splitlines(),
        active_line=dline,
        highlight_spans={dline: (c0, c1, "diag-target")},
        panel_after_line=(dline, panel),
        status_pos=f"Ln {dline + 1}, Col {c0 + 1}",
        status_right=f"clear-ls {sess.version} · 1 error",
    )
    out = out_dir / "diagnostics-compiler.png"
    render_png(h, out, width=820, height=440)
    return f"{len(diags)} compiler diagnostic(s)"


# ==============================================================================
# 12. Type Inference — Per-Call-Shape Summaries & Chains
# ==============================================================================
@scenario("inference-summaries", "inference-summaries.png", "Per-Call-Shape Summaries")
def run_inference_summaries(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/inference_summary.cr"
    text = sess.open_file(rel)
    hints = sess.inlay_hints(rel)
    h = build_window_html(
        filename=rel,
        badge="Type Inference · Per-Call Summaries & Chains",
        lines=text.splitlines(),
        hints_by_line=_hints_map(hints),
        status_pos=f"{len(hints)} inferred types",
        status_right=f"clear-ls {sess.version} · crystal",
    )
    out = out_dir / "inference-summaries.png"
    render_png(h, out, width=820, height=500)
    return f"{len(hints)} inlay hint(s)"


# ==============================================================================
# 13. Type Inference — Flow-Sensitive CFG Narrowing
# ==============================================================================
@scenario("inference-cfg", "inference-cfg.png", "Flow-Sensitive CFG Narrowing")
def run_inference_cfg(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/inference_cfg.cr"
    text = sess.open_file(rel)
    hints = sess.inlay_hints(rel)
    line, col = _find_pos(text, "input.strip")
    hov = sess.hover(rel, line, col)
    md = hov["contents"]["value"] if hov else "input : String"
    card = f'<div class="hover-card" style="top: 108px; left: 430px;">{render_hover_markdown(md)}</div>'
    h = build_window_html(
        filename=rel,
        badge="Type Inference · CFG Flow Narrowing",
        lines=text.splitlines(),
        hints_by_line=_hints_map(hints),
        active_line=line,
        highlight_spans={line: (col, col + len("input"), "hover-target")},
        overlay_html=card,
        status_pos=f"Ln {line + 1}, Col {col + 1}",
        status_right=f"clear-ls {sess.version} · crystal",
    )
    out = out_dir / "inference-cfg.png"
    render_png(h, out, width=820, height=450)
    return f"{len(hints)} hints + narrowed hover"


# ==============================================================================
# 14. Macro Support — Accessors & `record`
# ==============================================================================
@scenario("macros-accessor-record", "macros-accessor-record.png", "Accessors & record")
def run_macros_accessor(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/macros_accessor.cr"
    text = sess.open_file(rel)
    hints = sess.inlay_hints(rel)
    line, col = _find_pos(text, "box.label", len("box."))
    hov = sess.hover(rel, line, col)
    md = hov["contents"]["value"] if hov else "(no hover)"
    card = f'<div class="hover-card" style="top: 108px; left: 410px;">{render_hover_markdown(md)}</div>'
    h = build_window_html(
        filename=rel,
        badge="Macros · Accessors & record Provenance",
        lines=text.splitlines(),
        hints_by_line=_hints_map(hints),
        active_line=line,
        highlight_spans={line: (col, col + len("label"), "hover-target")},
        overlay_html=card,
        status_pos=f"Ln {line + 1}, Col {col + 1}",
        status_right=f"clear-ls {sess.version} · crystal",
    )
    out = out_dir / "macros-accessor-record.png"
    render_png(h, out, width=820, height=450)
    return f"{len(hints)} hints + macro provenance hover"


# ==============================================================================
# 15. Macro Support — Live Expansion, Hooks, Constant Mutation & Value Macros
# ==============================================================================
@scenario("macros-live-expansion", "macros-live-expansion.png", "Live Macro Expansion & Hooks")
def run_macros_live(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/macros_live.cr"
    text = sess.open_file(rel)
    hints = sess.inlay_hints(rel)
    line, col = _find_pos(text, "user.field_names", len("user."))
    hov = sess.hover(rel, line, col)
    md = hov["contents"]["value"] if hov else "(no hover)"
    card = f'<div class="hover-card" style="top: 285px; left: 380px;">{render_hover_markdown(md)}</div>'
    h = build_window_html(
        filename=rel,
        badge="Macros · Constant Mutation · finished Hook · Value Macros",
        lines=text.splitlines(),
        hints_by_line=_hints_map(hints),
        active_line=line,
        highlight_spans={line: (col, col + len("field_names"), "hover-target")},
        overlay_html=card,
        status_pos=f"Ln {line + 1}, Col {col + 1}",
        status_right=f"clear-ls {sess.version} · crystal",
    )
    out = out_dir / "macros-live-expansion.png"
    render_png(h, out, width=820, height=820)
    return f"{len(hints)} hints + finished-hook hover"


# ==============================================================================
# 16. C Bindings (FFI) & Compiler Built-ins
# ==============================================================================
@scenario("ffi-builtins", "ffi-builtins.png", "C Bindings (FFI) & Compiler Built-ins")
def run_ffi_builtins(sess: ShowcaseSession, out_dir: Path) -> str:
    rel = "src/ffi_builtins.cr"
    text = sess.open_file(rel)
    hints = sess.inlay_hints(rel)
    line, col = _find_pos(text, "LibC.strlen", len("LibC."))
    hov = sess.hover(rel, line, col)
    md = hov["contents"]["value"] if hov else "(no hover)"
    card = f'<div class="hover-card" style="top: 30px; left: 388px;">{render_hover_markdown(md)}</div>'
    h = build_window_html(
        filename=rel,
        badge="C Bindings (FFI) & Compiler Built-ins",
        lines=text.splitlines(),
        hints_by_line=_hints_map(hints),
        active_line=line,
        highlight_spans={line: (col, col + len("strlen"), "hover-target")},
        overlay_html=card,
        status_pos=f"Ln {line + 1}, Col {col + 1}",
        status_right=f"clear-ls {sess.version} · crystal",
    )
    out = out_dir / "ffi-builtins.png"
    render_png(h, out, width=820, height=450)
    return f"{len(hints)} hints + LibC hover"
