"""Crystal type and LSP presentation normalizers for cross-server assertions."""
import re
from typing import Any


def _split_top_level(text: str, sep: str) -> list[str]:
    """Splits *text* on *sep* only at nesting depth 0 (outside (), [], {})."""
    parts: list[str] = []
    depth = 0
    start = 0
    i = 0
    n = len(text)
    sl = len(sep)
    while i < n:
        ch = text[i]
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth = max(0, depth - 1)
        elif depth == 0 and text[i : i + sl] == sep:
            parts.append(text[start:i])
            i += sl
            start = i
            continue
        i += 1
    parts.append(text[start:])
    return parts


def _strip_outer_parens(text: str) -> str:
    s = text.strip()
    while len(s) >= 2 and s[0] == "(" and s[-1] == ")":
        depth = 0
        matched = True
        for i, ch in enumerate(s):
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0 and i != len(s) - 1:
                    matched = False
                    break
        if matched and depth == 0:
            s = s[1:-1].strip()
        else:
            break
    return s


_NAMED_ENTRY_RE = re.compile(r'^([a-zA-Z_][a-zA-Z0-9_]*|"[^"]+")\s*:(?!:)\s*(.+)$')
_STATIC_ARRAY_SHORTHAND_RE = re.compile(r"^(.+)\[(\d+)\]$")


def _find_top_level(text: str, needle: str) -> int:
    """Returns the first index of *needle* at nesting depth 0, or -1."""
    depth = 0
    n = len(text)
    nl = len(needle)
    for i in range(n):
        if depth == 0 and text[i : i + nl] == needle:
            return i
        ch = text[i]
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth = max(0, depth - 1)
    return -1


def normalize_crystal_type(type_str: str) -> str:
    """Canonicalizes Crystal type syntax across LSP implementations.

    Examples:
      - `String?` -> `Nil | String`
      - `::Array(Int32?)` -> `Array(Int32 | Nil)` (sorted: `Array(Int32 | Nil)`)
      - `{Int32, String}` -> `Tuple(Int32, String)`
      - `{a: Int32, b: String}` -> `NamedTuple(a: Int32, b: String)`
      - `(Int32, String -> Bool)` / `(Int32, String) -> Bool` -> `Proc(Int32, String, Bool)`
      - `Void*` -> `Pointer(Void)`
      - `Int32[4]` -> `StaticArray(Int32, 4)`
      - `Bytes` -> `Slice(UInt8)`
    """
    s = _strip_outer_parens(type_str.strip())
    if not s:
        return ""

    # 1. Top-level Proc arrow (`A, B -> R`, `(A, B) -> R`, `-> R`, right-associative).
    # Checked before `|` and `?` so `Int32 | String -> Bool?` groups as `Proc(Int32 | String, Bool | Nil)`
    # while `(Int32 -> String) | Nil` and `(Int32 -> String)?` keep `->` inside parens.
    arrow_idx = _find_top_level(s, "->")
    if arrow_idx >= 0:
        lhs = _strip_outer_parens(s[:arrow_idx].strip())
        rhs = s[arrow_idx + 2 :].strip()
        params: list[str] = []
        if lhs and lhs != "()":
            for p in _split_top_level(lhs, ","):
                p = p.strip()
                if p:
                    params.append(normalize_crystal_type(p))
        ret = normalize_crystal_type(rhs) if rhs else "Nil"
        return f"Proc({', '.join([*params, ret])})"

    # 2. Top-level unions (`A | B`).
    union_parts = _split_top_level(s, "|")
    if len(union_parts) > 1:
        flattened: list[str] = []
        for part in union_parts:
            norm = normalize_crystal_type(part)
            for sub in _split_top_level(norm, "|"):
                sub = sub.strip()
                if sub and sub not in flattened:
                    flattened.append(sub)
        flattened.sort()
        return " | ".join(flattened)

    # 3. Trailing `?` nilable shorthand: `T?` -> `Nil | T`.
    if s.endswith("?") and len(s) > 1:
        inner = normalize_crystal_type(s[:-1])
        return normalize_crystal_type(f"{inner} | Nil")

    # 4. Trailing `*` pointer shorthand: `Void*` -> `Pointer(Void)`.
    if s.endswith("*") and len(s) > 1:
        inner = normalize_crystal_type(s[:-1])
        return f"Pointer({inner})"

    # 5. Trailing `[N]` static array shorthand: `Int32[4]` -> `StaticArray(Int32, 4)`.
    m_sa = _STATIC_ARRAY_SHORTHAND_RE.match(s)
    if m_sa:
        elem_raw = m_sa.group(1).strip()
        if elem_raw and _find_top_level(s, "[") == len(m_sa.group(1)):
            return f"StaticArray({normalize_crystal_type(elem_raw)}, {m_sa.group(2)})"

    # Strip leading root namespace `::`.
    if s.startswith("::"):
        s = s[2:]

    # Stdlib prelude alias: `Bytes` == `Slice(UInt8)`.
    if s == "Bytes":
        return "Slice(UInt8)"

    # 6. Curly-brace literal forms: `{a: Int32, b: String}` -> `NamedTuple(...)`,
    # `{Int32, String}` -> `Tuple(...)`.
    if s.startswith("{") and s.endswith("}"):
        inner = s[1:-1].strip()
        if inner and _find_top_level(inner, "=>") < 0:
            raw_items = [a.strip() for a in _split_top_level(inner, ",")]
            named_matches = [_NAMED_ENTRY_RE.match(a) for a in raw_items]
            if raw_items and all(named_matches):
                entries = [
                    f"{m.group(1)}: {normalize_crystal_type(m.group(2))}"
                    for m in named_matches
                    if m is not None
                ]
                return f"NamedTuple({', '.join(entries)})"
            args = [normalize_crystal_type(a) for a in raw_items]
            return f"Tuple({', '.join(args)})"

    # 7. Generic instantiation `Name(Arg1, Arg2)` (preserving NamedTuple `k: V` entries).
    paren_idx = s.find("(")
    if paren_idx > 0 and s.endswith(")"):
        # Verify the opening `(` matches the final `)`.
        depth = 0
        closes_at_end = True
        for i in range(paren_idx, len(s)):
            if s[i] == "(":
                depth += 1
            elif s[i] == ")":
                depth -= 1
                if depth == 0 and i != len(s) - 1:
                    closes_at_end = False
                    break
        if closes_at_end and depth == 0:
            head = s[:paren_idx].strip()
            if head.startswith("::"):
                head = head[2:]
            inner = s[paren_idx + 1 : -1].strip()
            raw_args = _split_top_level(inner, ",") if inner else []
            norm_args: list[str] = []
            for a in raw_args:
                a = a.strip()
                m = _NAMED_ENTRY_RE.match(a)
                if m:
                    norm_args.append(f"{m.group(1)}: {normalize_crystal_type(m.group(2))}")
                else:
                    norm_args.append(normalize_crystal_type(a))
            return f"{head}({', '.join(norm_args)})"

    # Collapse whitespace around arrows/commas.
    s = re.sub(r"\s*->\s*", " -> ", s)
    s = re.sub(r"\s*=>\s*", " => ", s)
    s = re.sub(r"\s+", " ", s)
    return s.strip()


def extract_hover_text(hover_result: Any) -> str | None:
    """Extracts plain/markdown text from any valid LSP Hover result."""
    if not isinstance(hover_result, dict):
        return None
    contents = hover_result.get("contents")
    if contents is None:
        return None
    if isinstance(contents, str):
        return contents
    if isinstance(contents, dict):
        val = contents.get("value")
        return val if isinstance(val, str) else None
    if isinstance(contents, list):
        parts: list[str] = []
        for item in contents:
            if isinstance(item, str):
                parts.append(item)
            elif isinstance(item, dict) and isinstance(item.get("value"), str):
                parts.append(item["value"])
        return "\n".join(parts) if parts else None
    return None


def extract_hover_type_candidates(hover_text: str) -> list[str]:
    """Pulls plausible Crystal type expressions from hover markdown."""
    candidates: list[str] = []
    # 1. Fenced code blocks (first lines often look like `x : Type` or `def foo : Type`).
    blocks = re.findall(r"```[a-zA-Z0-9_-]*\n(.*?)```", hover_text, flags=re.S)
    lines: list[str] = []
    for b in blocks:
        lines.extend(b.splitlines())
    if not lines:
        lines = hover_text.splitlines()

    for line in lines:
        s = line.strip()
        if not s:
            continue
        candidates.append(s)
        # `name : Type` or `def foo(...) : Type`
        colon_parts = _split_top_level(s, ":")
        if len(colon_parts) >= 2:
            # Avoid splitting `Foo::Bar` by checking that `:` is not part of `::`.
            m = re.search(r"(?<!:):(?!:)\s*(.+)$", s)
            if m:
                rhs = m.group(1).strip()
                # Strip trailing inline comment or default `= ...` if present.
                rhs = re.split(r"\s+#\s+", rhs)[0].strip()
                candidates.append(rhs)
        # `→ Type` (call return arrow in hover prose; avoid splitting ASCII `->`
        # which is Crystal's Proc type literal syntax).
        if "→" in s:
            after = s.split("→", 1)[1].strip().strip("`")
            candidates.append(after)

    # Also inspect inline backticks in prose (`→ \`Int32\``).
    for tick in re.findall(r"`([^`\n]+)`", hover_text):
        candidates.append(tick.strip())

    return candidates


def hover_mentions_type(hover_text: str, expected_type: str) -> tuple[bool, str]:
    """Checks whether *hover_text* mentions *expected_type* (exact or normalized)."""
    if expected_type in hover_text:
        return True, f"exact match {expected_type!r}"
    target = normalize_crystal_type(expected_type)
    if not target:
        return False, "empty expected type"
    for cand in extract_hover_type_candidates(hover_text):
        norm = normalize_crystal_type(cand)
        if norm == target or target in norm:
            return True, f"normalized match {cand!r} -> {norm!r}"
    return False, f"expected type {expected_type!r} (norm {target!r}) not matched"


def normalize_completion_label(label: str) -> str:
    """Normalizes completion item labels across servers.

    Examples:
      - `foo(x : Int32)` -> `foo`
      - `foo()` -> `foo`
      - `name =` -> `name=`
      - `div { … }` -> `div`
    """
    s = label.strip()
    if not s:
        return ""
    # Handle setter spacing: `name =` -> `name=`
    if re.match(r"^[a-zA-Z_][a-zA-Z0-9_]*\s+=$", s):
        return re.sub(r"\s+=$", "=", s)
    # Strip trailing signature parens or block snippet preview.
    m = re.match(r"^(@?[a-zA-Z_][a-zA-Z0-9_?!]*=?)(?:\s*\(|\s*\{)", s)
    if m:
        return m.group(1)
    # Strip namespace prefix on qualified constant/type completions (`Lib::Foo` -> `Foo`).
    if re.match(r"^(?:::)?[A-Z][a-zA-Z0-9_]*(?:::[A-Z][a-zA-Z0-9_]*)+$", s):
        return s.rsplit("::", 1)[-1]
    return s
