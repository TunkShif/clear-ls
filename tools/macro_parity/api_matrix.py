#!/usr/bin/env python3
"""Static macro API matrix diff: Crystal compiler vs clear-ls.

    tools/macro_parity/api_matrix.py [options]

Parses the installed Crystal compiler's macro interpreter sources
(`compiler/crystal/macros/{types,methods}.cr` via `crystal env CRYSTAL_PATH`)
and diffs them against clear-ls's macro implementation
(`src/clear_ls/macros/{value,interpreter,methods}.cr` and
`src/clear_ls/semantics/decl_host.cr`).

Compares:
  1. Macro AST type hierarchy (`define_macro_types` vs `Macros::TYPE_PARENTS`)
  2. Top-level macro methods (`interpret_top_level_call?` vs `eval_top_level`)
  3. Direct `(ReceiverClass, method)` pairs (with inherited parent-class
     dispatch kept at the defining parent class, matching Crystal)

Options:
  --crystal-src DIR   Path to Crystal `src/` (default: detected via `crystal env`)
  --survey PATH       Optional `tools/macro_survey/out/records.jsonl` for weighting
  --class NAME        Filter method table to one receiver class
  --missing           Print every missing method grouped by class (default: on)
  --all               Print all cells (implemented, unsupported, missing, extra)
  --json PATH         Write full machine-readable report JSON to PATH
  --check BASELINE    Exit 1 if any previously implemented item regressed or if
                      Crystal added new uncategorized types/methods vs BASELINE
"""

from __future__ import annotations

import argparse
import collections
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CLEAR_VALUE = ROOT / "src/clear_ls/macros/value.cr"
CLEAR_INTERP = ROOT / "src/clear_ls/macros/interpreter.cr"
CLEAR_METHODS = ROOT / "src/clear_ls/macros/methods.cr"
CLEAR_DECL_HOST = ROOT / "src/clear_ls/semantics/decl_host.cr"
CLEAR_MACRO_TYPES = ROOT / "src/clear_ls/ide/macro_types.cr"
DEFAULT_SURVEY = ROOT / "tools/macro_survey/out/records.jsonl"

# Crystal defines `class MetaMacroVar` in methods.cr, registered as `MetaVar` in types.cr.
CRYSTAL_CLASS_ALIASES = {
    "MetaMacroVar": "MetaVar",
}

STR_LIT_RE = re.compile(r'"((?:[^"\\]|\\.)*)"')


def unescape_crystal_str(s: str) -> str:
    return s.replace('\\"', '"').replace("\\\\", "\\")


def extract_str_lits(text: str) -> list[str]:
    return [unescape_crystal_str(m.group(1)) for m in STR_LIT_RE.finditer(text)]


def detect_crystal_src() -> tuple[Path, str]:
    version = subprocess.check_output(
        ["crystal", "env", "CRYSTAL_VERSION"], text=True
    ).strip()
    cpath = subprocess.check_output(
        ["crystal", "env", "CRYSTAL_PATH"], text=True
    ).strip()
    for entry in cpath.split(":"):
        p = Path(entry).resolve()
        if (p / "compiler/crystal/macros/methods.cr").is_file():
            return p, version
    sys.exit(
        "could not locate compiler/crystal/macros/methods.cr on CRYSTAL_PATH; "
        "pass --crystal-src DIR"
    )


def indent_of(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def extract_case_whens(
    lines: list[str], start_idx: int, case_var: str, def_indent: int | None = None
) -> set[str]:
    """Extract string literals from `when ...` branches of `case <case_var>` starting at start_idx."""
    methods: set[str] = set()
    case_indent: int | None = None
    in_when_cont = False
    for i in range(start_idx, len(lines)):
        raw = lines[i]
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        ind = indent_of(raw)
        if def_indent is not None and ind <= def_indent and stripped == "end":
            break
        if case_indent is None:
            if stripped == f"case {case_var}":
                case_indent = ind
            continue
        if ind < case_indent:
            break
        if ind == case_indent:
            if stripped == "end":
                break
            if stripped.startswith("when "):
                head = stripped[5:].split(" then ", 1)[0]
                methods.update(extract_str_lits(head))
                in_when_cont = head.rstrip().endswith(",")
            else:
                in_when_cont = False
        elif in_when_cont and ind > case_indent:
            head = stripped.split(" then ", 1)[0]
            methods.update(extract_str_lits(head))
            in_when_cont = head.rstrip().endswith(",")
    return methods


def extract_set_constant(text: str, const_name: str) -> set[str]:
    m = re.search(rf"{re.escape(const_name)}\s*=\s*Set\{{(.*?)\}}", text, re.S)
    if not m:
        return set()
    return set(extract_str_lits(m.group(1)))


def extract_hash_set_constant(text: str, const_name: str) -> dict[str, set[str]]:
    out: dict[str, set[str]] = {}
    m = re.search(rf"{re.escape(const_name)}\s*=\s*\{{(.*?)\n\s*\}}", text, re.S)
    if not m:
        return out
    for entry in re.finditer(r'"([^"]+)"\s*=>\s*Set\{(.*?)\}', m.group(1), re.S):
        out[entry.group(1)] = set(extract_str_lits(entry.group(2)))
    return out


# ---------------------------------------------------------------------------
# Crystal compiler extraction
# ---------------------------------------------------------------------------


def parse_crystal_types(types_path: Path) -> dict[str, str | None]:
    text = types_path.read_text(encoding="utf-8")
    m = re.search(r"private def define_macro_types\n(.*?)\n    end\b", text, re.S)
    if not m:
        sys.exit(f"could not find define_macro_types in {types_path}")
    body = m.group(1)

    var_to_name: dict[str, str] = {}
    parents: dict[str, str | None] = {}

    for line in body.splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        m_no_ret = re.match(r'@macro_types\["([^"]+)"\]\s*=.*NoReturnMacroType', s)
        if m_no_ret:
            parents[m_no_ret.group(1)] = None
            continue
        m_ng = re.match(
            r'@macro_types\["([^"]+)"\]\s*=\s*(?:@\w+\s*=\s*)?(?:(\w+)\s*=\s*)?'
            r'NonGenericMacroType\.new\s+self,\s*"([^"]+)",\s*(\w+)',
            s,
        )
        if m_ng:
            key, var_name, type_name, parent_expr = m_ng.groups()
            if var_name:
                var_to_name[var_name] = type_name
            if parent_expr == "nil":
                parents[key] = None
            else:
                parents[key] = var_to_name.get(parent_expr, parent_expr)
    return parents


def parse_crystal_methods(methods_path: Path) -> tuple[set[str], dict[str, set[str]]]:
    lines = methods_path.read_text(encoding="utf-8").splitlines()
    top_level: set[str] = set()
    class_methods: dict[str, set[str]] = collections.defaultdict(set)
    array_tuple_shared: set[str] = set()

    current_class: str | None = None
    class_indent: int | None = None

    for i, line in enumerate(lines):
        stripped = line.strip()
        ind = indent_of(line)

        if stripped.startswith("private def interpret_array_or_tuple_method"):
            array_tuple_shared.update(extract_case_whens(lines, i + 1, "method", ind))
            continue

        m_cls = re.match(r"class\s+([A-Z]\w*)", stripped)
        if m_cls and ind == 2:
            raw_name = m_cls.group(1)
            current_class = CRYSTAL_CLASS_ALIASES.get(raw_name, raw_name)
            class_indent = ind
            continue

        if class_indent is not None and ind == class_indent and stripped == "end":
            current_class = None
            class_indent = None
            continue

        if current_class == "MacroInterpreter" and stripped.startswith(
            "def interpret_top_level_call?"
        ):
            top_level.update(extract_case_whens(lines, i + 1, "node.name", ind))
            continue

        if current_class and stripped.startswith("def interpret(method : String"):
            found = extract_case_whens(lines, i + 1, "method", ind)
            class_methods[current_class].update(found)

    # Crystal's ArrayLiteral & TupleLiteral both delegate to interpret_array_or_tuple_method.
    class_methods["ArrayLiteral"].update(array_tuple_shared)
    class_methods["TupleLiteral"].update(array_tuple_shared)

    # Crystal's MacroId & SymbolLiteral delegate to StringLiteral#interpret
    # (except stringify/class_name/symbolize which call super -> ASTNode).
    str_methods = set(class_methods.get("StringLiteral", set()))
    for delegator in ("MacroId", "SymbolLiteral"):
        class_methods[delegator].update(str_methods)
        for ast_only in ("stringify", "class_name", "symbolize"):
            class_methods[delegator].discard(ast_only)

    return top_level, dict(class_methods)


# ---------------------------------------------------------------------------
# clear-ls extraction
# ---------------------------------------------------------------------------


def parse_clear_types(value_path: Path) -> dict[str, str | None]:
    text = value_path.read_text(encoding="utf-8")
    m = re.search(r"TYPE_PARENTS\s*=\s*\{(.*?)\}\s*of\s+String\s*=>\s*String\?", text, re.S)
    if not m:
        sys.exit(f"could not find TYPE_PARENTS in {value_path}")
    parents: dict[str, str | None] = {}
    for line in m.group(1).splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        em = re.match(r'"([^"]+)"\s*=>\s*(nil|"([^"]+)")', s)
        if em:
            parents[em.group(1)] = None if em.group(2) == "nil" else em.group(3)
    return parents


def parse_clear_top_level(interp_path: Path) -> tuple[set[str], set[str]]:
    text = interp_path.read_text(encoding="utf-8")
    lines = text.splitlines()
    unsupported = extract_set_constant(text, "UNSUPPORTED_TOP_LEVEL")
    implemented: set[str] = set()
    for i, line in enumerate(lines):
        if line.strip().startswith("private def eval_top_level("):
            implemented.update(extract_case_whens(lines, i + 1, "name", indent_of(line)))
            break
    return implemented, unsupported


def find_def_line(lines: list[str], prefix: str) -> int | None:
    for i, line in enumerate(lines):
        if line.strip().startswith(prefix):
            return i
    return None


def parse_clear_methods(
    methods_path: Path, decl_host_path: Path
) -> tuple[dict[str, set[str]], dict[str, set[str]]]:
    m_text = methods_path.read_text(encoding="utf-8")
    m_lines = m_text.splitlines()
    d_text = decl_host_path.read_text(encoding="utf-8")
    d_lines = d_text.splitlines()

    impl: dict[str, set[str]] = collections.defaultdict(set)
    unsupported: dict[str, set[str]] = collections.defaultdict(set)

    for cls, names in extract_hash_set_constant(m_text, "UNSUPPORTED_METHODS").items():
        unsupported[cls].update(names)
    unsupported["TypeNode"].update(
        extract_set_constant(d_text, "UNSUPPORTED_TYPE_NODE_METHODS")
    )

    # 1. Universal ASTNode methods from `def interpret(...)`
    idx = find_def_line(m_lines, "def interpret(")
    if idx is not None:
        universal = extract_case_whens(m_lines, idx + 1, "name", indent_of(m_lines[idx]))
        # resolve / resolve? are scoped in resolve_value rather than universal on ASTNode
        has_resolve = "resolve" in universal or "resolve?" in universal
        universal.discard("resolve")
        universal.discard("resolve?")
        impl["ASTNode"].update(universal)
        if has_resolve:
            r_idx = find_def_line(m_lines, "private def resolve_value(")
            if r_idx is not None:
                res_classes = extract_case_whens(
                    m_lines, r_idx + 1, "recv.desc", indent_of(m_lines[r_idx])
                )
                res_classes.add("TypeNode")
                for rc in res_classes:
                    impl[rc].update({"resolve", "resolve?"})

        # RegexLiteral and StringInterpolation inline branches in `def interpret`
        end_idx = find_def_line(m_lines, "private def annotation_parts(") or len(m_lines)
        body = "\n".join(m_lines[idx:end_idx])
        m_re = re.search(r"when RegexV\n(.*?)\n\s+when NodeV", body, re.S)
        if m_re:
            impl["RegexLiteral"].update(extract_str_lits(m_re.group(1)))
        m_si = re.search(r"when StringInterpV\n(.*?)\n\s+when TypeNodeV", body, re.S)
        if m_si:
            impl["StringInterpolation"].update(extract_str_lits(m_si.group(1)))

    # 2. Value-family dispatch helpers
    helper_map = [
        ("private def interpret_number(", ["NumberLiteral"], "name"),
        ("private def interpret_string_raw(", ["StringLiteral", "SymbolLiteral", "MacroId"], "name"),
        ("private def interpret_char(", ["CharLiteral"], "name"),
        ("private def interpret_hash(", ["HashLiteral"], "name"),
        ("private def interpret_ntuple(", ["NamedTupleLiteral"], "name"),
        ("private def interpret_range(", ["RangeLiteral"], "name"),
    ]
    for prefix, classes, var in helper_map:
        h_idx = find_def_line(m_lines, prefix)
        if h_idx is not None:
            ms = extract_case_whens(m_lines, h_idx + 1, var, indent_of(m_lines[h_idx]))
            for cls in classes:
                impl[cls].update(ms)

    # ArrayLiteral / TupleLiteral (array-only methods: `of`, `clear`)
    a_idx = find_def_line(m_lines, "private def interpret_array(")
    if a_idx is not None:
        arr_ms = extract_case_whens(m_lines, a_idx + 1, "name", indent_of(m_lines[a_idx]))
        impl["ArrayLiteral"].update(arr_ms)
        impl["TupleLiteral"].update(arr_ms - {"of", "clear"})

    # 3. `interpret_node`: `case recv.desc` + inherited `if recv.is_a_type?(...)` blocks
    n_idx = find_def_line(m_lines, "private def interpret_node(")
    if n_idx is not None:
        case_indent: int | None = None
        cur_classes: list[str] = []
        end_node_idx = find_def_line(m_lines, "private def def_param_nodes(") or len(m_lines)
        i = n_idx + 1
        while i < end_node_idx:
            raw = m_lines[i]
            s = raw.strip()
            ind = indent_of(raw)
            if case_indent is None:
                if s == "case recv.desc":
                    case_indent = ind
                i += 1
                continue
            if ind == case_indent and s == "end":
                i += 1
                break
            if ind == case_indent and s.startswith("when "):
                cur_classes = extract_str_lits(s[5:])
                i += 1
                continue
            if cur_classes and ind == case_indent + 2:
                if s == "case name":
                    found = extract_case_whens(m_lines, i, "name")
                    for cls in cur_classes:
                        impl[cls].update(found)
                elif s.startswith("if name ==") or s.startswith("elsif name =="):
                    found = set(extract_str_lits(s))
                    for cls in cur_classes:
                        impl[cls].update(found)
            i += 1

        # Inherited parent-class blocks (`if recv.is_a_type?("...")`)
        parent_cls: str | None = None
        parent_indent: int | None = None
        while i < end_node_idx:
            raw = m_lines[i]
            s = raw.strip()
            ind = indent_of(raw)
            m_par = re.match(r'(?:if|elsif)\s+recv\.is_a_type\?\("([^"]+)"\)', s)
            if m_par:
                parent_cls = m_par.group(1)
                parent_indent = ind
                i += 1
                continue
            if parent_cls and parent_indent is not None:
                if ind == parent_indent and s == "end":
                    parent_cls = None
                    parent_indent = None
                elif ind == parent_indent + 2:
                    if s == "case name":
                        impl[parent_cls].update(extract_case_whens(m_lines, i, "name"))
                    elif s.startswith("if name =="):
                        impl[parent_cls].update(extract_str_lits(s))
            i += 1

    # 4. TypeNode methods in DeclTypeRef#call
    d_start = None
    for i, line in enumerate(d_lines):
        if line.strip().startswith("class DeclTypeRef"):
            d_start = i
            break
    if d_start is not None:
        for i in range(d_start, len(d_lines)):
            if d_lines[i].strip().startswith("def call("):
                impl["TypeNode"].update(
                    extract_case_whens(d_lines, i + 1, "method", indent_of(d_lines[i]))
                )
                break
    # TypeNode also inherits ASTNode `==`/`!=` (and handles `<`..`>=` in DeclTypeRef)
    impl["TypeNode"].update({"==", "!="})

    return dict(impl), dict(unsupported)


def parse_type_ref_methods(path: Path, class_prefix: str) -> set[str]:
    lines = path.read_text(encoding="utf-8").splitlines()
    start = None
    for i, line in enumerate(lines):
        if line.strip().startswith(class_prefix):
            start = i
            break
    if start is None:
        return set()
    for i in range(start, len(lines)):
        if lines[i].strip().startswith("def call("):
            return extract_case_whens(lines, i + 1, "method", indent_of(lines[i]))
    return set()


# ---------------------------------------------------------------------------
# Survey frequency loader (optional)
# ---------------------------------------------------------------------------


def load_survey_weights(path: Path) -> dict[str, int]:
    """Counts method call names observed in tools/macro_survey/out/records.jsonl."""
    counts: dict[str, int] = collections.Counter()
    if not path.is_file():
        return counts
    with path.open(encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                continue
            for m in rec.get("methods") or ():
                if isinstance(m, str):
                    counts[m] += 1
    return counts


# ---------------------------------------------------------------------------
# Diff & reporting
# ---------------------------------------------------------------------------


def ancestor_chain(cls: str, parents: dict[str, str | None]) -> list[str]:
    chain = [cls]
    cur = cls
    seen = {cls}
    while cur in parents and parents[cur] is not None:
        p = parents[cur]
        assert p is not None
        if p in seen:
            break
        seen.add(p)
        chain.append(p)
        cur = p
    return chain


def build_report(
    crystal_version: str,
    crystal_src: Path,
    c_types: dict[str, str | None],
    c_top: set[str],
    c_methods: dict[str, set[str]],
    l_types: dict[str, str | None],
    l_top_impl: set[str],
    l_top_unsup: set[str],
    l_methods: dict[str, set[str]],
    l_unsup: dict[str, set[str]],
    weights: dict[str, int],
    decl_type_ref: set[str],
    macro_type_ref: set[str],
) -> dict:
    # 1. Type hierarchy diff
    type_match = []
    type_parent_mismatch = []
    type_missing = []
    for name in sorted(c_types):
        if name not in l_types:
            type_missing.append({"name": name, "crystal_parent": c_types[name]})
        elif l_types[name] != c_types[name]:
            type_parent_mismatch.append(
                {
                    "name": name,
                    "crystal_parent": c_types[name],
                    "clear_parent": l_types[name],
                }
            )
        else:
            type_match.append(name)
    type_extra = [
        {"name": name, "clear_parent": l_types[name]}
        for name in sorted(l_types)
        if name not in c_types
    ]

    # 2. Top-level diff
    top_impl = sorted(m for m in c_top if m in l_top_impl)
    top_unsup = sorted(m for m in c_top if m not in l_top_impl and m in l_top_unsup)
    top_missing = sorted(
        m for m in c_top if m not in l_top_impl and m not in l_top_unsup
    )
    top_extra = sorted(m for m in (l_top_impl | l_top_unsup) if m not in c_top)

    # 3. Direct (Class, method) matrix diff
    def clear_handles(cls: str, meth: str) -> str:
        # Check class and its clear-ls ancestor chain for implemented/unsupported
        for anc in ancestor_chain(cls, l_types):
            if meth in l_methods.get(anc, set()):
                return "implemented"
        for anc in ancestor_chain(cls, l_types):
            if meth in l_unsup.get(anc, set()):
                return "unsupported"
        return "missing"

    cells: list[dict] = []
    by_class: dict[str, dict[str, list[str]]] = {}
    all_crystal_classes = sorted(c_methods.keys())
    for cls in all_crystal_classes:
        bucket = {"implemented": [], "unsupported": [], "missing": [], "extra": []}
        c_set = c_methods.get(cls, set())
        for meth in sorted(c_set):
            status = clear_handles(cls, meth)
            bucket[status].append(meth)
            cells.append(
                {
                    "class": cls,
                    "method": meth,
                    "status": status,
                    "survey_hits": weights.get(meth, 0),
                }
            )
        # Clear-ls extras defined directly on this class that Crystal doesn't accept on cls or its ancestors
        c_effective: set[str] = set()
        for anc in ancestor_chain(cls, c_types):
            c_effective.update(c_methods.get(anc, set()))
        for meth in sorted(l_methods.get(cls, set())):
            if meth not in c_effective:
                bucket["extra"].append(meth)
        by_class[cls] = bucket

    # Classes present only in clear-ls methods (e.g. OpAssign)
    for cls in sorted(l_methods.keys()):
        if cls not in by_class:
            c_effective = set()
            for anc in ancestor_chain(cls, c_types):
                c_effective.update(c_methods.get(anc, set()))
            extras = sorted(m for m in l_methods[cls] if m not in c_effective)
            if extras:
                by_class[cls] = {
                    "implemented": [],
                    "unsupported": [],
                    "missing": [],
                    "extra": extras,
                }

    totals = collections.Counter(c["status"] for c in cells)
    total_pairs = len(cells)

    return {
        "crystal_version": crystal_version,
        "types": {
            "crystal_count": len(c_types),
            "matched": len(type_match),
            "parent_mismatch": type_parent_mismatch,
            "missing": type_missing,
            "extra": type_extra,
        },
        "top_level": {
            "crystal_count": len(c_top),
            "implemented": top_impl,
            "unsupported": top_unsup,
            "missing": top_missing,
            "extra": top_extra,
        },
        "methods": {
            "total": total_pairs,
            "implemented": totals["implemented"],
            "unsupported": totals["unsupported"],
            "missing": totals["missing"],
            "by_class": by_class,
            "cells": cells,
        },
        "type_ref_parity": {
            "decl_type_ref": sorted(decl_type_ref),
            "macro_type_ref": sorted(macro_type_ref),
            "decl_only": sorted(decl_type_ref - macro_type_ref),
            "macro_only": sorted(macro_type_ref - decl_type_ref),
        },
    }


def pct(n: int, d: int) -> str:
    return f"{n}/{d} ({100.0 * n / d:.1f}%)" if d else "0/0"


def print_report(
    report: dict, *, crystal_src: Path, show_class: str | None, show_all: bool
) -> None:
    t = report["types"]
    tl = report["top_level"]
    m = report["methods"]
    print(f"Crystal {report['crystal_version']} ({crystal_src})")
    print()
    print(
        f"Macro types:     {pct(t['matched'], t['crystal_count'])} match"
        f", {len(t['parent_mismatch'])} parent mismatch"
        f", {len(t['missing'])} missing"
        f", {len(t['extra'])} clear-ls extra"
    )
    if t["parent_mismatch"]:
        for item in t["parent_mismatch"]:
            print(
                f"  PARENT MISMATCH {item['name']}: "
                f"crystal={item['crystal_parent']} vs clear-ls={item['clear_parent']}"
            )
    if t["missing"]:
        print("  MISSING TYPES: " + ", ".join(x["name"] for x in t["missing"]))
    if t["extra"]:
        print("  CLEAR-LS EXTRA TYPES: " + ", ".join(x["name"] for x in t["extra"]))

    print(
        f"Top-level calls: {pct(len(tl['implemented']), tl['crystal_count'])} implemented"
        f", {len(tl['unsupported'])} intentionally fail-closed"
        f", {len(tl['missing'])} missing"
        f", {len(tl['extra'])} clear-ls extra"
    )
    if tl["missing"]:
        print("  MISSING TOP-LEVEL: " + ", ".join(tl["missing"]))
    if show_all and tl["unsupported"]:
        print("  FAIL-CLOSED TOP-LEVEL: " + ", ".join(tl["unsupported"]))
    if tl["extra"]:
        print("  EXTRA TOP-LEVEL: " + ", ".join(tl["extra"]))

    print(
        f"Method pairs:    {pct(m['implemented'], m['total'])} implemented"
        f", {m['unsupported']} intentionally fail-closed"
        f", {m['missing']} missing"
    )
    tr = report.get("type_ref_parity")
    if tr:
        print(
            f"TypeRef parity:  DeclTypeRef={len(tr['decl_type_ref'])}"
            f", MacroTypeRef={len(tr['macro_type_ref'])}"
            f", decl_only={len(tr['decl_only'])}"
            f", macro_only={len(tr['macro_only'])}"
        )
        if tr["decl_only"]:
            print("  DECL-ONLY TypeNode methods: " + ", ".join(tr["decl_only"]))
        if show_all and tr["macro_only"]:
            print("  MACRO-ONLY TypeNode methods: " + ", ".join(tr["macro_only"]))
    print()

    # Per-class summary table
    print(f"{'Class':<22} {'Impl':>5} {'Unsup':>5} {'Miss':>5} {'Extra':>5}  Missing methods")
    print("-" * 92)
    for cls, b in sorted(
        m["by_class"].items(),
        key=lambda kv: (-len(kv[1]["missing"]), kv[0]),
    ):
        if show_class and cls != show_class:
            continue
        if not show_all and not b["missing"] and not b["extra"] and not show_class:
            continue
        miss_preview = ", ".join(b["missing"])
        print(
            f"{cls:<22} {len(b['implemented']):>5} {len(b['unsupported']):>5} "
            f"{len(b['missing']):>5} {len(b['extra']):>5}  {miss_preview}"
        )
        if show_all or show_class:
            if b["implemented"]:
                print(f"    impl:  {', '.join(b['implemented'])}")
            if b["unsupported"]:
                print(f"    unsup: {', '.join(b['unsupported'])}")
            if b["extra"]:
                print(f"    extra: {', '.join(b['extra'])}")

    # Survey-weighted top missing methods if survey data was loaded
    weighted = [
        c for c in m["cells"] if c["status"] == "missing" and c["survey_hits"] > 0
    ]
    if weighted:
        print()
        print("Top missing methods by macro_survey frequency:")
        weighted.sort(key=lambda c: (-c["survey_hits"], c["class"], c["method"]))
        for c in weighted[:25]:
            print(f"  {c['survey_hits']:>5}  {c['class']}#{c['method']}")


def check_baseline(report: dict, baseline_path: Path) -> int:
    base = json.loads(baseline_path.read_text(encoding="utf-8"))
    errors: list[str] = []

    if report["types"]["parent_mismatch"]:
        errors.append(
            f"type parent mismatches: {report['types']['parent_mismatch']}"
        )
    if report["types"]["missing"]:
        errors.append(
            f"missing macro types: {[x['name'] for x in report['types']['missing']]}"
        )
    if report["top_level"]["missing"]:
        errors.append(
            f"uncategorized top-level methods: {report['top_level']['missing']}"
        )

    base_cells = {
        (c["class"], c["method"]): c["status"] for c in base["methods"]["cells"]
    }
    cur_cells = {
        (c["class"], c["method"]): c["status"] for c in report["methods"]["cells"]
    }

    for key, old_status in sorted(base_cells.items()):
        new_status = cur_cells.get(key)
        if old_status == "implemented" and new_status != "implemented":
            errors.append(
                f"regression: {key[0]}#{key[1]} was implemented, now {new_status}"
            )
        elif old_status == "unsupported" and new_status == "missing":
            errors.append(
                f"regression: {key[0]}#{key[1]} dropped from unsupported to missing"
            )

    new_missing = [
        f"{k[0]}#{k[1]}"
        for k, status in sorted(cur_cells.items())
        if k not in base_cells and status == "missing"
    ]
    if new_missing:
        errors.append(
            f"new uncategorized Crystal methods ({len(new_missing)}): "
            + ", ".join(new_missing[:20])
        )

    base_tr = base.get("type_ref_parity")
    cur_tr = report.get("type_ref_parity")
    if base_tr and cur_tr:
        dropped_macro = sorted(set(base_tr["macro_type_ref"]) - set(cur_tr["macro_type_ref"]))
        if dropped_macro:
            errors.append(f"MacroTypeRef regressions: {dropped_macro}")
        new_decl_only = sorted(set(cur_tr["decl_only"]) - set(base_tr["decl_only"]))
        if new_decl_only:
            errors.append(f"new DeclTypeRef/MacroTypeRef drift (decl_only): {new_decl_only}")

    if errors:
        print("BASELINE CHECK FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1
    print(f"BASELINE CHECK OK (vs {baseline_path})")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--crystal-src", type=Path, help="Path to Crystal src/ directory")
    ap.add_argument("--survey", type=Path, default=DEFAULT_SURVEY, help="Path to macro_survey records.jsonl")
    ap.add_argument("--class", dest="show_class", help="Filter output to one receiver class")
    ap.add_argument("--all", action="store_true", help="Show all classes and categories")
    ap.add_argument("--json", dest="json_out", type=Path, help="Write full JSON report to PATH")
    ap.add_argument("--check", type=Path, help="Check against saved JSON baseline (exit 1 on regression/new gaps)")
    args = ap.parse_args()

    if args.crystal_src:
        crystal_src = args.crystal_src.resolve()
        crystal_version = "custom"
    else:
        crystal_src, crystal_version = detect_crystal_src()

    c_types = parse_crystal_types(crystal_src / "compiler/crystal/macros/types.cr")
    c_top, c_methods = parse_crystal_methods(
        crystal_src / "compiler/crystal/macros/methods.cr"
    )

    l_types = parse_clear_types(CLEAR_VALUE)
    l_top_impl, l_top_unsup = parse_clear_top_level(CLEAR_INTERP)
    l_methods, l_unsup = parse_clear_methods(CLEAR_METHODS, CLEAR_DECL_HOST)
    decl_type_ref = parse_type_ref_methods(CLEAR_DECL_HOST, "class DeclTypeRef")
    macro_type_ref = parse_type_ref_methods(CLEAR_MACRO_TYPES, "class MacroTypeRef")
    weights = load_survey_weights(args.survey)

    report = build_report(
        crystal_version,
        crystal_src,
        c_types,
        c_top,
        c_methods,
        l_types,
        l_top_impl,
        l_top_unsup,
        l_methods,
        l_unsup,
        weights,
        decl_type_ref,
        macro_type_ref,
    )

    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    print_report(
        report,
        crystal_src=crystal_src,
        show_class=args.show_class,
        show_all=args.all,
    )

    if args.check:
        return check_baseline(report, args.check)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
