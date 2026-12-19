from __future__ import annotations
"""HTML/CSS editor-card renderer + headless Chrome screenshotter + Pillow GIF
stitcher for `tools/showcase/`.

Renders real `clear-ls` LSP data (inlay hints, hover cards, signature help,
completion popups, peek windows, references panels, code actions, rename bars,
and compiler diagnostics) into crisp 2x PNGs and lightweight animated GIFs.
"""

import html
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
from PIL import Image


def find_chrome() -> str:
    env_chrome = os.environ.get("CHROME_BIN")
    if env_chrome and os.path.isfile(env_chrome):
        return env_chrome
    candidates = [
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
    ]
    for c in candidates:
        if os.path.isfile(c):
            return c
    for name in ("google-chrome", "chromium", "chromium-browser"):
        found = shutil.which(name)
        if found:
            return found
    raise FileNotFoundError(
        "Chrome/Chromium not found. Install Google Chrome or set CHROME_BIN."
    )


TOKEN_RE = re.compile(
    r"(?P<comment>#[^\n]*)"
    r'|(?P<string>"(?:\\.|[^"\\])*")'
    r"|(?P<char>'(?:\\.|[^'\\])')"
    r"|(?P<sym>:[a-z_][a-zA-Z0-9_?!]*)"
    r"|(?P<ivar>@@?[a-z_][a-zA-Z0-9_]*)"
    r"|(?P<const>\b[A-Z][a-zA-Z0-9_]*\b)"
    r"|(?P<kw>\b(?:class|module|struct|record|enum|lib|fun|alias|macro|def|end|if|elsif|else|unless|case|when|in|do|return|true|false|nil|require|property|getter|setter|abstract|include|extend|private|protected|sizeof|typeof|of|self)\b)"
    r"|(?P<num>\b\d+(?:_\d+)*(?:\.\d+)?(?:_[ui](?:8|16|32|64|128)|_f(?:32|64))?\b)"
    r"|(?P<call>\b[a-z_][a-zA-Z0-9_]*[?!]?(?=\s*[\(\{]|\s+do\b))"
    r"|(?P<ident>\b[a-z_][a-zA-Z0-9_]*[?!]?)"
    r"|(?P<op>[=<>!+\-*/|&:?.,\[\]\(\)\{\}%]+)"
)


def highlight_crystal(seg: str) -> str:
    out: list[str] = []
    pos = 0
    for m in TOKEN_RE.finditer(seg):
        if m.start() > pos:
            out.append(html.escape(seg[pos : m.start()]))
        kind = m.lastgroup
        txt = m.group()
        if kind == "string":
            parts = re.split(r"(#\{[^}]*\})", txt)
            rendered = []
            for p in parts:
                if p.startswith("#{") and p.endswith("}"):
                    inner = highlight_crystal(p[2:-1])
                    rendered.append(
                        f'<span class="tok-interp">#{{</span>{inner}<span class="tok-interp">}}</span>'
                    )
                else:
                    rendered.append(f'<span class="tok-str">{html.escape(p)}</span>')
            out.append("".join(rendered))
        else:
            cls = {
                "comment": "tok-comment",
                "char": "tok-str",
                "sym": "tok-sym",
                "ivar": "tok-ivar",
                "const": "tok-type",
                "kw": "tok-kw",
                "num": "tok-num",
                "call": "tok-fn",
                "ident": "tok-ident",
                "op": "tok-op",
            }.get(kind, "")
            out.append(f'<span class="{cls}">{html.escape(txt)}</span>')
        pos = m.end()
    if pos < len(seg):
        out.append(html.escape(seg[pos:]))
    return "".join(out)


def render_code_line(
    line: str,
    hints: list[tuple[int, str]] | None = None,
    highlight_span: tuple[int, int] | None = None,
    highlight_class: str = "hover-target",
    cursor_col: int | None = None,
) -> str:
    hints = hints or []
    points = {0, len(line)}
    hint_map: dict[int, list[str]] = {}
    for col, label in hints:
        c = max(0, min(len(line), col))
        points.add(c)
        hint_map.setdefault(c, []).append(label)
    if highlight_span:
        points.add(max(0, min(len(line), highlight_span[0])))
        points.add(max(0, min(len(line), highlight_span[1])))
    if cursor_col is not None:
        points.add(max(0, min(len(line), cursor_col)))

    sorted_pts = sorted(points)
    out: list[str] = []
    for i, p in enumerate(sorted_pts):
        if p in hint_map:
            for lbl in hint_map[p]:
                out.append(f'<span class="inlay">{html.escape(lbl.strip())}</span>')
        if cursor_col is not None and p == cursor_col:
            out.append('<span class="cursor"></span>')
        if i + 1 < len(sorted_pts):
            nxt = sorted_pts[i + 1]
            seg = line[p:nxt]
            if seg:
                rendered = highlight_crystal(seg)
                if highlight_span and p >= highlight_span[0] and nxt <= highlight_span[1]:
                    out.append(f'<span class="{highlight_class}">{rendered}</span>')
                else:
                    out.append(rendered)
    return "".join(out) or "&nbsp;"


def render_hover_markdown(md: str) -> str:
    """Convert clear-ls hover markdown into styled HTML blocks."""
    blocks = [b.strip() for b in md.strip().split("\n\n") if b.strip()]
    parts: list[str] = []
    for b in blocks:
        if b.startswith("```"):
            lines = b.splitlines()
            code = "\n".join(lines[1:-1] if lines[-1].startswith("```") else lines[1:])
            parts.append(f'<div class="hover-sig">{highlight_crystal(code)}</div>')
        else:
            # Render inline `code`, *italic*, and newlines
            esc = html.escape(b)
            esc = re.sub(r"`([^`]+)`", r"<code>\1</code>", esc)
            esc = re.sub(r"\*([^*]+)\*", r"<em>\1</em>", esc)
            esc = esc.replace("\n", "<br>")
            cls = "hover-ret" if b.startswith("→") else "hover-meta"
            parts.append(f'<div class="{cls}">{esc}</div>')
    return "".join(parts)


BASE_CSS = """
* { box-sizing: border-box; margin: 0; padding: 0; }
body {
  background: #0d1117;
  font-family: "Maple Mono", "SF Mono", Menlo, monospace;
  display: inline-block;
  padding: 20px;
  -webkit-font-smoothing: antialiased;
}
.window {
  width: 780px;
  background: #1a1b26;
  border-radius: 12px;
  border: 1px solid #2f3549;
  box-shadow: 0 20px 50px rgba(0, 0, 0, 0.55);
  overflow: visible;
  position: relative;
}
.titlebar {
  height: 36px;
  background: #16161e;
  border-bottom: 1px solid #292e42;
  border-radius: 12px 12px 0 0;
  display: flex;
  align-items: center;
  padding: 0 14px;
  gap: 8px;
}
.dot { width: 11px; height: 11px; border-radius: 50%; }
.dot.r { background: #f7768e; }
.dot.y { background: #e0af68; }
.dot.g { background: #9ece6a; }
.tab {
  margin-left: 10px;
  font-size: 12.5px;
  color: #c0caf5;
  background: #1a1b26;
  padding: 4px 12px;
  border-radius: 6px;
  border: 1px solid #292e42;
}
.badge {
  margin-left: auto;
  font-size: 11px;
  color: #7aa2f7;
  background: rgba(122, 162, 247, 0.12);
  border: 1px solid rgba(122, 162, 247, 0.28);
  padding: 2px 9px;
  border-radius: 999px;
}
.editor {
  padding: 14px 16px 16px 0;
  font-size: 13.5px;
  line-height: 22.5px;
  position: relative;
  color: #c0caf5;
}
.line {
  display: flex;
  align-items: baseline;
  min-height: 22.5px;
  padding-right: 12px;
}
.line.active-line { background: rgba(41, 46, 66, 0.55); }
.lnum {
  width: 46px;
  flex-shrink: 0;
  text-align: right;
  padding-right: 16px;
  color: #414868;
  user-select: none;
  font-size: 12px;
}
.line.active-line .lnum { color: #7aa2f7; }
.code { white-space: pre; position: relative; flex: 1; }

.tok-kw { color: #bb9af7; font-style: italic; }
.tok-type { color: #2ac3de; }
.tok-fn { color: #7aa2f7; }
.tok-str { color: #9ece6a; }
.tok-sym { color: #e0af68; }
.tok-interp { color: #89ddff; }
.tok-num { color: #ff9e64; }
.tok-ivar { color: #f7768e; }
.tok-ident { color: #c0caf5; }
.tok-op { color: #89ddff; }
.tok-comment { color: #565f89; font-style: italic; }

.inlay {
  display: inline-block;
  font-size: 11.5px;
  line-height: 16.5px;
  color: #737aa2;
  background: rgba(122, 162, 247, 0.10);
  border: 1px solid rgba(122, 162, 247, 0.18);
  border-radius: 4px;
  padding: 0 5px;
  margin: 0 3px 0 4px;
  vertical-align: 1px;
  font-style: normal;
}
.hover-target {
  background: rgba(122, 162, 247, 0.22);
  border-bottom: 1.5px solid #7aa2f7;
  border-radius: 2px;
}
.diag-target {
  background: rgba(247, 118, 142, 0.16);
  text-decoration: underline wavy #f7768e;
  text-underline-offset: 3px;
  border-radius: 2px;
}
.rename-target {
  background: rgba(224, 175, 104, 0.22);
  border-bottom: 1.5px solid #e0af68;
  border-radius: 2px;
}
.cursor {
  display: inline-block;
  width: 2px;
  height: 16px;
  background: #7aa2f7;
  vertical-align: -3px;
  margin-right: -2px;
}

/* Floating Hover / Signature / Action Cards */
.hover-card {
  position: absolute;
  background: #16161e;
  border: 1px solid #3b4261;
  border-radius: 8px;
  box-shadow: 0 12px 32px rgba(0, 0, 0, 0.65);
  padding: 10px 14px;
  max-width: 440px;
  min-width: 240px;
  z-index: 10;
  font-size: 12.5px;
  line-height: 19px;
}
.hover-sig {
  background: #1f2335;
  border: 1px solid #292e42;
  border-radius: 5px;
  padding: 5px 9px;
  margin-bottom: 7px;
  color: #c0caf5;
  white-space: pre-wrap;
}
.hover-ret { color: #c0caf5; margin-bottom: 5px; }
.hover-ret code, .hover-meta code {
  color: #2ac3de;
  background: rgba(42, 195, 222, 0.10);
  padding: 1px 5px;
  border-radius: 4px;
  font-size: 12px;
}
.hover-meta { color: #9aa5ce; font-size: 12px; margin-top: 3px; }
.sig-active {
  color: #ff9e64;
  font-weight: 700;
  text-decoration: underline;
  text-underline-offset: 2px;
}
.sig-counter {
  font-size: 11px;
  color: #7aa2f7;
  margin-bottom: 5px;
  display: flex;
  justify-content: space-between;
}

/* Completion / Code Action Popup */
.comp-popup {
  position: absolute;
  background: #16161e;
  border: 1px solid #3b4261;
  border-radius: 8px;
  box-shadow: 0 12px 32px rgba(0, 0, 0, 0.65);
  padding: 5px;
  width: 355px;
  z-index: 10;
  font-size: 12.5px;
}
.comp-row {
  display: flex;
  align-items: center;
  padding: 4px 8px;
  border-radius: 5px;
  gap: 8px;
  color: #a9b1d6;
}
.comp-row.selected { background: #283457; color: #ffffff; }
.comp-kind {
  font-size: 10px;
  font-weight: 700;
  padding: 1px 5px;
  border-radius: 4px;
  min-width: 36px;
  text-align: center;
}
.kind-snip { background: rgba(158, 206, 106, 0.18); color: #9ece6a; }
.kind-var  { background: rgba(247, 118, 142, 0.16); color: #f7768e; }
.kind-fn   { background: rgba(122, 162, 247, 0.16); color: #7aa2f7; }
.kind-kw   { background: rgba(187, 154, 247, 0.16); color: #bb9af7; }
.kind-act  { background: rgba(224, 175, 104, 0.18); color: #e0af68; }
.comp-label { font-weight: 600; }
.comp-detail {
  margin-left: auto;
  font-size: 11.5px;
  color: #737aa2;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
  max-width: 200px;
}
.comp-row.selected .comp-detail { color: #c0caf5; }

/* Inline Peek / References / Diagnostic Panel */
.panel {
  margin: 8px 14px 4px 46px;
  background: #16161e;
  border: 1px solid #3b4261;
  border-left: 3px solid #7aa2f7;
  border-radius: 6px;
  overflow: hidden;
  font-size: 12.5px;
}
.panel.diag-panel { border-left-color: #f7768e; }
.panel-header {
  background: #1f2335;
  padding: 4px 10px;
  font-size: 11.5px;
  color: #7aa2f7;
  border-bottom: 1px solid #292e42;
  display: flex;
  justify-content: space-between;
}
.panel.diag-panel .panel-header { color: #f7768e; }
.panel-body { padding: 6px 10px; line-height: 20px; color: #c0caf5; white-space: pre-wrap; }
.ref-row {
  display: flex;
  gap: 10px;
  padding: 2px 4px;
  border-radius: 4px;
}
.ref-loc { color: #7aa2f7; min-width: 195px; flex-shrink: 0; font-size: 12px; }
.ref-code { color: #a9b1d6; white-space: pre; overflow: hidden; text-overflow: ellipsis; }

/* Rename prompt bar */
.rename-box {
  position: absolute;
  background: #16161e;
  border: 1.5px solid #e0af68;
  border-radius: 7px;
  box-shadow: 0 10px 28px rgba(0, 0, 0, 0.65);
  padding: 6px 10px;
  z-index: 12;
  display: flex;
  align-items: center;
  gap: 8px;
  font-size: 12.5px;
}
.rename-lbl { color: #e0af68; font-size: 11px; font-weight: 700; text-transform: uppercase; }
.rename-input {
  background: #1f2335;
  border: 1px solid #3b4261;
  border-radius: 4px;
  padding: 2px 8px;
  color: #ffffff;
  min-width: 110px;
}

.statusbar {
  height: 28px;
  background: #16161e;
  border-top: 1px solid #292e42;
  border-radius: 0 0 12px 12px;
  display: flex;
  align-items: center;
  padding: 0 14px;
  font-size: 11.5px;
  color: #565f89;
  gap: 14px;
}
.mode-pill {
  font-weight: 700;
  font-size: 10.5px;
  padding: 1px 7px;
  border-radius: 4px;
  letter-spacing: 0.4px;
}
.mode-normal { background: #7aa2f7; color: #16161e; }
.mode-insert { background: #9ece6a; color: #16161e; }
.mode-visual { background: #e0af68; color: #16161e; }
.status-right { margin-left: auto; color: #7aa2f7; }
"""


def build_window_html(
    filename: str,
    badge: str,
    lines: list[str],
    hints_by_line: dict[int, list[tuple[int, str]]] | None = None,
    active_line: int | None = None,
    highlight_spans: dict[int, tuple[int, int, str]] | None = None,
    cursor: tuple[int, int] | None = None,
    overlay_html: str = "",
    panel_after_line: tuple[int, str] | None = None,
    mode: str = "NORMAL",
    status_pos: str = "",
    status_right: str = "clear-ls · crystal",
    extra_css: str = "",
) -> str:
    hints_by_line = hints_by_line or {}
    highlight_spans = highlight_spans or {}
    rendered: list[str] = []
    for idx, ln in enumerate(lines):
        is_act = active_line == idx
        hspan = highlight_spans.get(idx)
        span = (hspan[0], hspan[1]) if hspan else None
        hcls = hspan[2] if hspan else "hover-target"
        ccol = cursor[1] if (cursor and cursor[0] == idx) else None
        code_html = render_code_line(ln, hints_by_line.get(idx), span, hcls, ccol)
        cls = "line active-line" if is_act else "line"
        rendered.append(
            f'<div class="{cls}"><span class="lnum">{idx + 1}</span>'
            f'<span class="code">{code_html}</span></div>'
        )
        if panel_after_line and panel_after_line[0] == idx:
            rendered.append(panel_after_line[1])

    mode_cls = {
        "NORMAL": "mode-normal",
        "INSERT": "mode-insert",
        "RENAME": "mode-visual",
    }.get(mode, "mode-normal")

    return f"""<!doctype html><html><head><meta charset="utf-8"><style>{BASE_CSS}
{extra_css}
</style></head>
<body>
<div class="window">
  <div class="titlebar">
    <span class="dot r"></span><span class="dot y"></span><span class="dot g"></span>
    <span class="tab">{html.escape(filename)}</span>
    <span class="badge">{html.escape(badge)}</span>
  </div>
  <div class="editor">
    {''.join(rendered)}
    {overlay_html}
  </div>
  <div class="statusbar">
    <span class="mode-pill {mode_cls}">{html.escape(mode)}</span>
    <span>{html.escape(filename)}</span>
    <span>{html.escape(status_pos)}</span>
    <span class="status-right">{html.escape(status_right)}</span>
  </div>
</div>
</body></html>"""


def _trim_image(img: Image.Image, pad: int = 36) -> Image.Image:
    rgb = img.convert("RGB")
    bg = rgb.getpixel((0, 0))
    px = rgb.load()
    w, h = rgb.size
    min_x, min_y, max_x, max_y = w, h, 0, 0
    for y in range(h):
        for x in range(w):
            if px[x, y] != bg:
                if x < min_x:
                    min_x = x
                if y < min_y:
                    min_y = y
                if x > max_x:
                    max_x = x
                if y > max_y:
                    max_y = y
    if max_x <= min_x or max_y <= min_y:
        return rgb
    return rgb.crop(
        (max(0, min_x - pad), max(0, min_y - pad), min(w, max_x + pad), min(h, max_y + pad))
    )


def render_png(html_str: str, out_png: Path, width: int = 820, height: int = 680) -> tuple[int, int]:
    chrome = find_chrome()
    out_png.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="clear-ls-render-") as td:
        tmp_html = Path(td) / "card.html"
        tmp_png = Path(td) / "raw.png"
        tmp_html.write_text(html_str)
        subprocess.run(
            [
                chrome,
                "--headless=new",
                "--disable-gpu",
                "--hide-scrollbars",
                "--force-device-scale-factor=2",
                f"--window-size={width},{height}",
                f"--screenshot={tmp_png}",
                f"file://{tmp_html}",
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        cropped = _trim_image(Image.open(tmp_png))
        cropped.save(out_png, optimize=True)
        return cropped.size


def render_gif(
    frames: list[tuple[str, int]],
    out_gif: Path,
    width: int = 820,
    height: int = 490,
) -> tuple[int, int, int]:
    """Render `(html_str, duration_ms)` frames at a fixed viewport into an
    optimized animated GIF."""
    chrome = find_chrome()
    out_gif.parent.mkdir(parents=True, exist_ok=True)
    imgs: list[Image.Image] = []
    durations: list[int] = []
    with tempfile.TemporaryDirectory(prefix="clear-ls-gif-") as td:
        td_path = Path(td)
        for idx, (html_str, dur_ms) in enumerate(frames):
            tmp_html = td_path / f"f{idx:02d}.html"
            tmp_png = td_path / f"f{idx:02d}.png"
            tmp_html.write_text(html_str)
            subprocess.run(
                [
                    chrome,
                    "--headless=new",
                    "--disable-gpu",
                    "--hide-scrollbars",
                    "--force-device-scale-factor=2",
                    f"--window-size={width},{height}",
                    f"--screenshot={tmp_png}",
                    f"file://{tmp_html}",
                ],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            im = Image.open(tmp_png).convert("RGB").resize((width, height), Image.Resampling.LANCZOS)
            imgs.append(im)
            durations.append(dur_ms)

    pal_frames = [
        im.quantize(colors=128, method=Image.Quantize.MEDIANCUT, dither=Image.Dither.NONE)
        for im in imgs
    ]
    pal_frames[0].save(
        out_gif,
        save_all=True,
        append_images=pal_frames[1:],
        duration=durations,
        loop=0,
        optimize=True,
    )
    return width, height, len(pal_frames)
