#!/usr/bin/env python3
"""Focused declaration-macro baseline report from tools/macros/survey/out/records.jsonl.

Usage:
  python3 tools/macros/survey/decl_report.py RECORDS [CRYSTAL_SRC] [CORPUS_DIR]
"""
import collections
import json
import re
import sys

# ---------------- constants & classification rules ----------------

ALL_HOOKS = ("inherited", "included", "extended", "method_added", "finished", "method_missing")

# Built-in macros in clear-ls (`Items::Lower#lower_builtin_call`, receiverless).
BUILTIN_MACROS = {
    "getter", "getter?", "getter!",
    "setter",
    "property", "property?", "property!",
    "class_getter", "class_getter?", "class_getter!",
    "class_setter",
    "class_property", "class_property?", "class_property!",
    "record",
    "forward_missing_to",
}

# Type-graph reflection answerable from parsed declarations (partial DefMap).
T1_METHODS = {
    "resolve", "resolve?", "ancestors", "superclass", "type_vars", "methods",
    "constants", "constant", "has_constant?", "annotation", "annotations",
    "subclasses", "all_subclasses", "has_method?", "abstract?", "module?", "class?",
    "struct?", "union?", "union_types", "nilable?", "instance_vars", "class_vars",
    "overrides?", "private?", "public?", "visibility", "instance", "class",
    "size_type", "keys_type", "parse_type", "type_var", "has_inner_pointers?",
    "includers", "generic_args",
}

T1_ON_TYPE = {
    "name", "includes?", "<", "<=", ">", ">=", "==", "!=", "class", "instance",
    "size", "methods", "annotation", "annotations", "keys", "type_vars",
}

T3_FUNCS = {"run", "read_file", "read_file?", "env", "system", "`", "file_exists?"}

BUILTIN_CONSTS = {
    "Crystal::VERSION", "Crystal::LLVM_VERSION", "Crystal::DESCRIPTION",
    "Crystal::HOST_TRIPLE", "Crystal::TARGET_TRIPLE", "Crystal::BUILD_COMMIT",
    "Crystal::BUILD_DATE", "Crystal::PATH", "Crystal::LIBRARY_PATH", "Crystal::LIBRARY_RPATH",
}

CONST_STORAGE_OPS = {
    "[]", "[]=", "<<", "each", "size", "keys", "values", "has_key?", "includes?",
    "empty?", "map", "select", "find", "push", "first", "last", "each_with_index",
    "reject", "any?", "dig", "join", "unshift", "pop", "shift", "delete", "clear",
    "concat", "merge!",
}

MUTATING_OPS = {
    "<<", "[]=", "push", "pop", "shift", "unshift", "delete", "clear",
    "concat", "merge!", "reject!", "select!", "compact!", "uniq!", "sort!",
    "reverse!", "insert", "swap",
}

KEY_SHARDS = [
    ("Marten", ("martenframework--marten",)),
    ("Athena", (
        "athena-framework--clock",
        "athena-framework--console",
        "athena-framework--contracts",
        "athena-framework--dependency-injection",
        "athena-framework--serializer",
    )),
    ("Kemal", ("kemalcr--kemal",)),
    ("Crystal stdlib", ("stdlib",)),
    ("Ameba", ("crystal-ameba--ameba",)),
    ("Redis", ("jgaskins--redis",)),
]


def short_path(p, src=None, corp=None):
    if src and p.startswith(src):
        return "src/" + p[len(src):]
    if corp and p.startswith(corp):
        return p[len(corp):]
    m = re.search(r"/share/crystal/src/(.+)$", p)
    if m:
        return "src/" + m.group(1)
    m = re.search(r"/tools/macros/survey/corpus/(.+)$", p)
    if m:
        return m.group(1)
    return p


def bucket(g):
    if g == "stdlib":
        return "stdlib"
    if g == "compiler":
        return "compiler"
    return "shards"


def typeish_recv(rk):
    return (
        rk.startswith("@type")
        or rk.startswith("@top_level")
        or rk == "Path"
        or rk.split(".")[-1] in (
            "resolve", "resolve?", "superclass", "ancestors", "type_vars",
            "subclasses", "all_subclasses", "union_types", "instance",
            "class", "parse_type", "type",
        )
    )


def classify_body(feats_list, methods_list, paths_list, in_def=False):
    """Exact aggregate.py body-analysis classification: returns (tier, reasons)."""
    f = collections.Counter()
    for d in feats_list:
        f.update(d)
    methods = [m for ml in methods_list for m in ml]
    paths = [p for pl in paths_list for p in pl]
    reasons = {0: [], 1: [], 2: [], 3: []}
    for fn in T3_FUNCS:
        if f.get(fn):
            reasons[3].append(fn)
    if f.get("@def"):
        reasons[2].append("@def")
    if f.get("typeof"):
        reasons[2].append("typeof in macro code")
    for rk, n in methods:
        if n == "instance_vars":
            reasons[2].append("instance_vars" + (" in def body" if in_def else " (expands into a def body)"))
        elif n in T1_METHODS:
            reasons[1].append(("@type." if rk.startswith("@type") else ".") + n)
        elif n in T1_ON_TYPE and typeish_recv(rk):
            reasons[1].append(rk.split(".")[0] + "." + n)
        elif rk == "Path" and n in CONST_STORAGE_OPS:
            reasons[1].append("constant-as-storage Path." + n)
        elif rk.startswith("Path.") and n in MUTATING_OPS:
            reasons[1].append("constant-as-storage " + rk + "." + n)
    if f.get("@type"):
        reasons[1].append("@type")
    if f.get("@top_level"):
        reasons[1].append("@top_level")
    if f.get("type_cmp"):
        reasons[1].append("type comparison")
    tparams = [p for p in paths if re.fullmatch(r"[A-Z][A-Z0-9]?", p)]
    if tparams:
        reasons[2 if in_def else 1].append("generic type param " + tparams[0])
    other_paths = [p for p in paths if p not in BUILTIN_CONSTS and p not in tparams]
    if other_paths:
        reasons[1].append("constant/type path " + other_paths[0])
    tier = max([t for t in (3, 2, 1) if reasons[t]] or [0])
    return tier, reasons


def parts(r):
    return (
        [r["own"]["feat"], r["deferred"]["feat"]],
        [r["own"]["methods"], r["deferred"]["methods"]],
        [r["own"]["paths"], r["deferred"]["paths"]],
    )


def reason_key(x):
    x = re.sub(r"^(constant/type path|generic type param) .*", r"\1", x)
    x = re.sub(r"^\w+\.(?=[a-z_]+[?!]?$)", ".", x)
    return x


def pct(n, total):
    return f"{100.0 * n / total:.1f}%" if total else "0.0%"


def fmt_cnt(n, total):
    return f"{n} ({pct(n, total)})"


def macro_label(m):
    return f"{m['ns']}.{m['name']}" if m["ns"] else m["name"]


def analyze_const_mutation(rec):
    """Detect direct Path/Path.* mutations, indirect Path[] + var mutation, and Path storage reads."""
    direct_ops = []
    read_ops = []
    has_path_index = False
    var_mut_ops = []

    for part in ("own", "deferred"):
        for rk, n in rec[part]["methods"]:
            is_path = (rk == "Path" or rk.startswith("Path."))
            if is_path:
                if n in MUTATING_OPS:
                    direct_ops.append((part, f"{rk}.{n}"))
                elif n in CONST_STORAGE_OPS:
                    read_ops.append((part, f"{rk}.{n}"))
                    if n == "[]":
                        has_path_index = True
            elif rk in ("var", "var.[]") and n in MUTATING_OPS:
                var_mut_ops.append((part, f"{rk}.{n}"))

    indirect = (not direct_ops) and has_path_index and bool(var_mut_ops)
    return {
        "direct_ops": direct_ops,
        "indirect": indirect,
        "var_mut_ops": var_mut_ops if indirect else [],
        "read_ops": read_ops,
    }


def main():
    if len(sys.argv) < 2:
        print("Usage: python3 decl_report.py RECORDS [CRYSTAL_SRC] [CORPUS_DIR]", file=sys.stderr)
        sys.exit(2)

    rec_path = sys.argv[1]
    src_prefix = sys.argv[2].rstrip("/") + "/" if len(sys.argv) > 2 else None
    corp_prefix = sys.argv[3].rstrip("/") + "/" if len(sys.argv) > 3 else None

    def sp(p):
        return short_path(p, src_prefix, corp_prefix)

    files, macros, inlines, calls, rfails, types_, incs, defs_ = [], [], [], [], [], [], [], []
    with open(rec_path) as fh:
        for line in fh:
            r = json.loads(line)
            k = r["k"]
            if k == "file":
                files.append(r)
            elif k == "macro":
                macros.append(r)
            elif k == "inline":
                inlines.append(r)
            elif k == "call":
                calls.append(r)
            elif k == "reparse_fail":
                rfails.append(r)
            elif k == "type":
                types_.append(r)
            elif k in ("include", "extend"):
                incs.append(r)
            elif k == "def":
                defs_.append(r)

    # ---------------- classify macros & inlines ----------------
    for m in macros:
        fl, ml, pl = parts(m)
        m["tier"], m["reasons"] = classify_body(fl, ml, pl)
        m["tier_own"], _ = classify_body(fl[:1], ml[:1], pl[:1])
        m["feat"] = collections.Counter()
        m["feat"].update(fl[0])
        m["feat"].update(fl[1])
        m["defines"] = bool(m["defkw"])
        m["cmut"] = analyze_const_mutation(m)

    for i in inlines:
        fl, ml, pl = parts(i)
        i["tier"], i["reasons"] = classify_body(fl, ml, pl, in_def=i["in_def"])
        i["onlyflag"] = (
            set(fl[0]) <= {"if", "unless", "flag?", "compare_versions"}
            and all(
                n in ("flag?", "compare_versions", ">=", "<", ">", "<=", "==", "!=", "&&", "||", "!")
                for _, n in ml[0]
            )
            and not fl[1]
        )
        i["cmut"] = analyze_const_mutation(i)

    # ---------------- type graph & approximate call resolution ----------------
    def vis_groups(g):
        return (g,) if g == "stdlib" else (g, "stdlib")

    TYPES = collections.defaultdict(dict)
    for t in types_:
        d = TYPES[t["group"]].setdefault(t["name"], {"kind": t["kind"], "supers": set()})
        if t["super"]:
            d["supers"].add((t["super"].lstrip(":"), t["outer"]))
        if t["kind"] != "module":
            d["kind"] = t["kind"]
    TYPES["stdlib"].setdefault("", {"kind": "module", "supers": set()})
    for inc in incs:
        d = TYPES[inc["group"]].setdefault(inc["ns"], {"kind": "module", "supers": set()})
        d["supers"].add((inc["target"].lstrip(":"), inc["ns"]))

    SUFFIX = collections.defaultdict(lambda: collections.defaultdict(list))
    for g, tm in TYPES.items():
        for n in tm:
            SUFFIX[g][n.split("::")[-1]].append(n)

    DEFS = collections.defaultdict(set)
    for d in defs_:
        DEFS[d["group"]].add(d["name"])

    def chain(ns):
        ps = ns.split("::") if ns else []
        return ["::".join(ps[:idx]) for idx in range(len(ps), -1, -1)]

    def lookup_type(x, from_ns, group):
        x = re.sub(r"\(.*", "", x)
        for g in vis_groups(group):
            for pre in chain(from_ns):
                full = f"{pre}::{x}" if pre else x
                if full in TYPES[g]:
                    return g, full
        last = x.split("::")[-1]
        for g in vis_groups(group):
            for full in SUFFIX[g].get(last, ()):
                if full.endswith(x):
                    return g, full
        return None

    _anc = {}

    def ancestors(full, group):
        key = (full, group)
        if key in _anc:
            return _anc[key]
        _anc[key] = [full]
        res, seen, todo = [], set(), [full]
        while todo:
            t = todo.pop(0)
            if t in seen:
                continue
            seen.add(t)
            res.append(t)
            kind = None
            for g in vis_groups(group):
                d = TYPES[g].get(t)
                if not d:
                    continue
                kind = kind or d["kind"]
                for sup, outer in d["supers"]:
                    r = lookup_type(sup, outer, group)
                    if r:
                        todo.append(r[1])
            if kind == "class" and "Reference" not in seen:
                todo.append("Reference")
            if kind == "struct" and "Value" not in seen:
                todo.append("Value")
            if kind in ("class", "struct") and "Object" not in seen:
                todo.append("Object")
        _anc[key] = res
        return res

    def arity_ok(m, c):
        if c["npos"] < m["req"] - c["nnamed"]:
            return False
        if m["max"] != -1 and c["npos"] > m["max"]:
            return False
        return True

    MAC_BY = collections.defaultdict(list)
    for m in macros:
        if not m["hook"]:
            MAC_BY[(m["ns"], m["name"])].append(m)
    NAMES = {m["name"] for m in macros if not m["hook"]}

    def resolve_call(c):
        if c["name"] not in NAMES:
            return None
        g = c["group"]

        def pick(scopes):
            for sc in scopes:
                ms = [
                    m for m in MAC_BY.get((sc, c["name"]), ())
                    if m["group"] in vis_groups(g) and arity_ok(m, c)
                ]
                if ms:
                    return max(ms, key=lambda m: m["tier"])
            return None

        if c["recv"]:
            r = lookup_type(c["recv"].lstrip(":"), c["ns"], g)
            if not r:
                return None
            m = pick(ancestors(r[1], g))
            return (m, "recv") if m else None
        scopes = []
        for pre in chain(c["ns"]):
            for a in ancestors(pre, g):
                if a not in scopes:
                    scopes.append(a)
        m = pick(scopes)
        if m:
            return m, "scope"
        if c["name"] in DEFS[g] or c["name"] in DEFS["stdlib"]:
            return None
        ms = [
            m for m in macros
            if m["name"] == c["name"] and not m["hook"] and m["group"] == g and arity_ok(m, c)
        ]
        if ms:
            return max(ms, key=lambda m: m["tier"]), "name-only"
        return None

    resolved = []
    for c in calls:
        r = resolve_call(c)
        if r:
            resolved.append((c, r[0], r[1]))

    # ---------------- transitive T3 (ECR / run wrappers) & declaration tier ----------------
    # Map each nest > 0 resolved call to its enclosing macro (nearest macro at line <= call.line in same file).
    macros_by_path = collections.defaultdict(list)
    for m in macros:
        macros_by_path[m["path"]].append(m)
    for ms in macros_by_path.values():
        ms.sort(key=lambda x: x["line"])

    def enclosing_macro(path, line):
        cand = None
        for m in macros_by_path.get(path, ()):
            if m["line"] <= line:
                cand = m
            else:
                break
        return cand

    callees_of = collections.defaultdict(set)
    key_of = lambda m: (m["path"], m["line"], m["name"])
    m_by_key = {key_of(m): m for m in macros}
    for c, target, _ in resolved:
        if c["nest"] > 0:
            enc = enclosing_macro(c["path"], c["line"])
            if enc is not None:
                callees_of[key_of(enc)].add(key_of(target))

    t3_keys = {key_of(m) for m in macros if m["tier"] == 3}
    changed = True
    while changed:
        changed = False
        for k_enc, targets in callees_of.items():
            if k_enc not in t3_keys and (targets & t3_keys):
                t3_keys.add(k_enc)
                changed = True

    for m in macros:
        m["transitive_t3"] = (key_of(m) in t3_keys) and (m["tier"] < 3)
        # Declaration tier:
        #   T3: direct or transitive run/ECR/env/read_file/system/backtick
        #   T2: hooks (inherited/included/extended/method_added/finished/method_missing) OR @def/instance_vars/typeof
        #   T1: partial-DefMap reflection / constants
        #   T0: pure AST
        if m["tier"] == 3 or m["transitive_t3"]:
            m["decl_tier"] = 3
        elif m["hook"] or m["tier"] == 2:
            m["decl_tier"] = 2
        else:
            m["decl_tier"] = m["tier"]

    # ---------------- implicit hook triggers ----------------
    hooks_by = collections.defaultdict(list)
    for m in macros:
        if m["name"] in ("included", "inherited", "extended"):
            hooks_by[(m["ns"], m["name"])].append(m)

    # Identify modules whose `included` hook defines nested `finished` or `inherited` hooks.
    nested_hooks_by_ns = collections.defaultdict(set)
    for m in macros:
        if m["hook"] and m["nest"] > 0:
            nested_hooks_by_ns[m["ns"]].add(m["name"])

    implicit_triggers = []  # (kind, group, target_ns, body_tier, decl_tier, nested_hooks)
    for inc in incs:
        kind = "include" if inc["k"] == "include" else "extend"
        hname = "included" if kind == "include" else "extended"
        r = lookup_type(inc["target"].lstrip(":"), inc["ns"], inc["group"])
        if r and (ms := hooks_by.get((r[1], hname))):
            bt = max(m["tier"] for m in ms)
            rt = max(m["decl_tier"] for m in ms)
            implicit_triggers.append((kind, inc["group"], r[1], bt, rt, nested_hooks_by_ns.get(r[1], set())))

    for t_ in types_:
        if not t_["super"]:
            continue
        r = lookup_type(t_["super"].lstrip(":"), t_["outer"], t_["group"])
        if not r:
            continue
        ms = [m for a in ancestors(r[1], t_["group"]) for m in hooks_by.get((a, "inherited"), ())]
        if ms:
            bt = max(m["tier"] for m in ms)
            rt = max(m["decl_tier"] for m in ms)
            implicit_triggers.append(("inherit", t_["group"], r[1], bt, rt, set()))

    # ---------------- output helpers ----------------
    out = []
    P = out.append

    def table(header, rows):
        P("| " + " | ".join(header) + " |")
        P("|" + "|".join("---" for _ in header) + "|")
        for row in rows:
            P("| " + " | ".join(str(x) for x in row) + " |")
        P("")

    def is_builtin_call(c):
        return c["recv"] is None and c["name"] in BUILTIN_MACROS

    # Pre-slice key populations
    direct_resolved = [(c, m, h) for c, m, h in resolved if c["nest"] == 0]
    nested_resolved = [(c, m, h) for c, m, h in resolved if c["nest"] > 0]
    decl_calls = [(c, m, h) for c, m, h in direct_resolved if not c["in_def"] and not c["expr"]]
    decl_calls_non_builtin = [(c, m, h) for c, m, h in decl_calls if not is_builtin_call(c)]
    direct_inline_decl = [i for i in inlines if not i["in_def"] and i["nest"] == 0]
    nested_inline_decl = [i for i in inlines if not i["in_def"] and i["nest"] > 0]

    decl_called_keys = {key_of(m) for _, m, _ in decl_calls}

    # ---------------- Header & Corpus Summary ----------------
    P("# Declaration Macro Survey Baseline")
    P("")
    P(f"- Source dataset: `{rec_path}`")
    P(f"- Corpus: **{len(files)}** files ({sum(1 for f in files if not f['ok'])} parse failures), "
      f"**{len(macros)}** macro defs, **{len(inlines)}** inline macro nodes, "
      f"**{len(calls)}** candidate call sites (**{len(resolved)}** resolved; **{len(direct_resolved)}** direct, **{len(nested_resolved)}** nested).")
    P(f"- Macro-body / `{{% if %}}` reparse failures in extractor: {len(rfails)}.")
    P("")

    # ---------------- Section 1: Call-Site Position Breakdown ----------------
    P("## 1. Call-Site Position Breakdown (`in_def` x `expr` x scope)")
    P("")
    P("Exact `extract.cr` semantics:")
    P("- `in_def: false, expr: false` = **declaration-position statement** at top level (`ns == \"\"`) or inside a type body (`ns != \"\"`).")
    P("- `in_def: false, expr: true` = expression outside any `def` body (RHS of constant/default args, or final expression inside `do ... end` blocks like `describe`/`it` specs and `record ... do ECR.def_to_s ... end` because `FileVisitor` does not mark `Block#body` as stmt).")
    P("- `in_def: true, expr: false` = non-final statement inside a `def` body (or body of `initialize` / setter / `: Nil` def).")
    P("- `in_def: true, expr: true` = value-position expression inside a `def` body.")
    P("")

    pos_rows = []
    pos_specs = [
        ("Declaration position: top-level", False, False, False),
        ("Declaration position: type-body", False, False, True),
        ("Non-def expression: top-level (specs / consts / DSL blocks)", False, True, False),
        ("Non-def expression: type-body (consts / record blocks)", False, True, True),
        ("Def-body statement: top-level def", True, False, False),
        ("Def-body statement: type method", True, False, True),
        ("Def-body expression: top-level def", True, True, False),
        ("Def-body expression: type method", True, True, True),
    ]
    for label, in_def, expr, in_type in pos_specs:
        cand_d = sum(1 for c in calls if c["nest"] == 0 and c["in_def"] == in_def and c["expr"] == expr and (c["ns"] != "") == in_type)
        res_d = [m for c, m, _ in direct_resolved if c["in_def"] == in_def and c["expr"] == expr and (c["ns"] != "") == in_type]
        res_n = [m for c, m, _ in nested_resolved if c["in_def"] == in_def and c["expr"] == expr and (c["ns"] != "") == in_type]
        pos_rows.append((label, cand_d, len(res_d), pct(len(res_d), len(direct_resolved)), len(res_n)))
    pos_rows.append(("**TOTAL**", sum(1 for c in calls if c["nest"] == 0), len(direct_resolved), "100.0%", len(nested_resolved)))
    table(["position", "candidate calls (direct)", "resolved direct", "% of direct", "resolved nested"], pos_rows)

    P("### 1.1 Declaration-position direct calls (`in_def: false, expr: false, nest: 0`)")
    P("")
    d_rows = []
    for b in ("stdlib", "compiler", "shards", "ALL"):
        xs = [(c, m) for c, m, _ in decl_calls if b == "ALL" or bucket(c["group"]) == b]
        top_n = sum(1 for c, _ in xs if c["ns"] == "")
        type_n = sum(1 for c, _ in xs if c["ns"] != "")
        builtin_n = sum(1 for c, _ in xs if is_builtin_call(c))
        non_builtin = len(xs) - builtin_n
        blk_n = sum(1 for c, _ in xs if c["block"])
        non_builtin_blk = sum(1 for c, _ in xs if not is_builtin_call(c) and c["block"])
        defkw_n = sum(1 for _, m in xs if m["defines"])
        non_defkw_n = len(xs) - defkw_n
        d_rows.append((
            b, len(xs), top_n, type_n,
            fmt_cnt(builtin_n, len(xs)), fmt_cnt(non_builtin, len(xs)),
            f"{blk_n} ({non_builtin_blk} non-built-in)",
            defkw_n, non_defkw_n,
        ))
    table(
        ["caller group", "decl calls", "top-level", "type-body", "built-in hardcoded", "non-built-in", "with block", "target has defkw", "target defkw=[]"],
        d_rows,
    )

    P("Note: `target defkw=[]` at declaration position consists largely of state-registration DSL macros (e.g., Marten's `before_*`/`after_*` callback macros and `Di.provide` / `Kemal::HandlerInterface.only` / spec `test` macros) whose bodies mutate constants or emit expressions rather than literal `def`/`class` text directly.")
    P("")

    # ---------------- Section 2: defkw Breakdown ----------------
    P("## 2. `defkw` Breakdown (Declarations Generated by Macros)")
    P("")
    kw_macro_all = collections.Counter()
    kw_macro_nonhook = collections.Counter()
    kw_macro_hook = collections.Counter()
    kw_macro_b = collections.defaultdict(collections.Counter)
    for m in macros:
        for kw in m["defkw"]:
            if kw == "nested_macro":
                continue  # duplicates "macro" in extract.cr
            kw_macro_all[kw] += 1
            if m["hook"]:
                kw_macro_hook[kw] += 1
            else:
                kw_macro_nonhook[kw] += 1
            kw_macro_b[kw][bucket(m["group"])] += 1

    kw_decl_calls = collections.Counter()
    kw_decl_calls_non_builtin = collections.Counter()
    for c, m, _ in decl_calls:
        for kw in m["defkw"]:
            if kw == "nested_macro":
                continue
            kw_decl_calls[kw] += 1
            if not is_builtin_call(c):
                kw_decl_calls_non_builtin[kw] += 1

    kw_inline_decl = collections.Counter()
    for i in direct_inline_decl:
        for kw in i["defkw"]:
            if kw == "nested_macro":
                continue
            kw_inline_decl[kw] += 1

    all_kws = sorted(
        set(kw_macro_all) | set(kw_inline_decl),
        key=lambda k: (-kw_macro_all[k], -kw_decl_calls[k], k),
    )
    kw_rows = []
    for kw in all_kws:
        label = "`macro` (nested)" if kw == "macro" else f"`{kw}`"
        kw_rows.append((
            label,
            kw_macro_all[kw],
            kw_macro_nonhook[kw],
            kw_macro_hook[kw],
            kw_macro_b[kw]["stdlib"],
            kw_macro_b[kw]["compiler"],
            kw_macro_b[kw]["shards"],
            kw_decl_calls[kw],
            kw_decl_calls_non_builtin[kw],
            kw_inline_decl[kw],
        ))
    table(
        ["defkw", "macro defs", "non-hook", "hook", "stdlib", "compiler", "shards", "decl calls", "non-built-in decl calls", "inline decls"],
        kw_rows,
    )

    # ---------------- Section 3: Inline Declaration Macros ----------------
    P("## 3. Inline Declaration Macros (`in_def: false`)")
    P("")
    P(f"Direct (`nest == 0`): **{len(direct_inline_decl)}** inline declaration nodes (plus {len(nested_inline_decl)} nested inside macro bodies, excluded below to avoid double-counting).")
    P("")

    in_rows = []
    for b in ("stdlib", "compiler", "shards", "ALL"):
        xs = [i for i in direct_inline_decl if b == "ALL" or bucket(i["group"]) == b]
        kinds = collections.Counter(i["kind"] for i in xs)
        top_n = sum(1 for i in xs if i["ns"] == "")
        type_n = sum(1 for i in xs if i["ns"] != "")
        flag_n = sum(1 for i in xs if i["onlyflag"])
        non_flag = len(xs) - flag_n
        t_c = collections.Counter(i["tier"] for i in xs)
        in_rows.append((
            b, len(xs), top_n, type_n,
            kinds["MacroIf"], kinds["MacroFor"], kinds["MacroExpression"], kinds["MacroVerbatim"],
            fmt_cnt(flag_n, len(xs)), fmt_cnt(non_flag, len(xs)),
            t_c[0], t_c[1], t_c[2], t_c[3],
        ))
    table(
        ["group", "total", "top-level", "type-body", "MacroIf", "MacroFor", "MacroExpr", "Verbatim", "flag/ver only (L1)", "non-trivial (P2)", "T0", "T1", "T2", "T3"],
        in_rows,
    )

    P("Non-trivial inline declaration macros (`in_def: false, nest: 0`, excluding `flag?`/`compare_versions`-only `MacroIf`):")
    P("")
    nt_inlines = [i for i in direct_inline_decl if not i["onlyflag"]]
    nt_rows = []
    for kind in ("MacroIf", "MacroFor", "MacroExpression", "MacroVerbatim"):
        xs = [i for i in nt_inlines if i["kind"] == kind]
        tc = collections.Counter(i["tier"] for i in xs)
        has_defkw = sum(1 for i in xs if i["defkw"])
        nt_rows.append((kind, len(xs), has_defkw, tc[0], tc[1], tc[2], tc[3]))
    tc_all = collections.Counter(i["tier"] for i in nt_inlines)
    nt_rows.append(("**TOTAL**", len(nt_inlines), sum(1 for i in nt_inlines if i["defkw"]), tc_all[0], tc_all[1], tc_all[2], tc_all[3]))
    table(["kind", "count", "has defkw", "T0", "T1", "T2", "T3"], nt_rows)

    for tier_num in (1, 3):
        rc = collections.Counter()
        for i in nt_inlines:
            if i["tier"] >= tier_num:
                for r_ in set(reason_key(y) for y in i["reasons"][tier_num]):
                    rc[r_] += 1
        fmt_r = lambda k: "backtick" if k == "`" else f"`{k}`"
        P(f"- Inline decl T{tier_num} top reasons: " + (", ".join(f"{fmt_r(k)} {v}" for k, v in rc.most_common(8)) or "none"))
    P("")

    # ---------------- Section 4: Macro Hooks ----------------
    P("## 4. Macro Hooks (`inherited`, `included`, `extended`, `method_added`, `finished`, `method_missing`)")
    P("")
    hk_rows = []
    for hname in ALL_HOOKS:
        ms = [m for m in macros if m["hook"] and m["name"] == hname]
        direct_n = sum(1 for m in ms if m["nest"] == 0)
        nested_n = sum(1 for m in ms if m["nest"] > 0)
        bc = collections.Counter(bucket(m["group"]) for m in ms)
        tc = collections.Counter(m["tier"] for m in ms)
        tt3 = sum(1 for m in ms if m["transitive_t3"])
        kws = collections.Counter(kw for m in ms for kw in m["defkw"] if kw != "nested_macro")
        top_kw = ", ".join(f"{k}({v})" for k, v in kws.most_common(4)) or "-"
        hk_rows.append((
            f"`{hname}`", len(ms), direct_n, nested_n,
            bc["stdlib"], bc["compiler"], bc["shards"],
            tc[0], tc[1], tc[2], tc[3], tt3,
            top_kw,
        ))
    all_hooks = [m for m in macros if m["hook"]]
    bc_all = collections.Counter(bucket(m["group"]) for m in all_hooks)
    tc_all = collections.Counter(m["tier"] for m in all_hooks)
    tt3_all = sum(1 for m in all_hooks if m["transitive_t3"])
    hk_rows.append((
        "**TOTAL**", len(all_hooks),
        sum(1 for m in all_hooks if m["nest"] == 0),
        sum(1 for m in all_hooks if m["nest"] > 0),
        bc_all["stdlib"], bc_all["compiler"], bc_all["shards"],
        tc_all[0], tc_all[1], tc_all[2], tc_all[3], tt3_all,
        "",
    ))
    table(
        ["hook", "defs", "direct", "nested", "stdlib", "compiler", "shards", "body T0", "body T1", "body T2", "body T3", "trans T3", "top defkw"],
        hk_rows,
    )
    P(f"Note: 1 `inherited` hook (`Ameba::Rule::Base.inherited`) is transitively T3 because it calls `read_type_doc` (`run`). `extended` and `method_added` have 0 definitions in this corpus.")
    P("")

    P("### 4.1 Implicit Hook Triggers (`include`, `extend`, `class < Super`)")
    P("")
    trig_rows = []
    for kind in ("include", "extend", "inherit"):
        xs = [tr for tr in implicit_triggers if tr[0] == kind]
        bt = collections.Counter(tr[3] for tr in xs)
        reg_fin = sum(1 for tr in xs if "finished" in tr[5])
        reg_inh = sum(1 for tr in xs if "inherited" in tr[5])
        trig_rows.append((kind, len(xs), bt[0], bt[1], bt[2], bt[3], reg_fin, reg_inh))
    bt_all = collections.Counter(tr[3] for tr in implicit_triggers)
    trig_rows.append((
        "**TOTAL**", len(implicit_triggers), bt_all[0], bt_all[1], bt_all[2], bt_all[3],
        sum(1 for tr in implicit_triggers if "finished" in tr[5]),
        sum(1 for tr in implicit_triggers if "inherited" in tr[5]),
    ))
    table(
        ["trigger", "count", "body T0", "body T1", "body T2", "body T3", "registers nested `finished`", "registers nested `inherited`"],
        trig_rows,
    )

    inc_targets = collections.Counter((tr[2], tr[3], tuple(sorted(tr[5]))) for tr in implicit_triggers if tr[0] == "include")
    inh_targets = collections.Counter((tr[2], tr[3]) for tr in implicit_triggers if tr[0] == "inherit")
    P("- Top triggered `included` modules: " + ", ".join(
        f"`{ns}` (body T{t}" + (f", +{','.join(nh)}" if nh else "") + f") x{c}"
        for (ns, t, nh), c in inc_targets.most_common(10)
    ))
    P("- Top triggered `inherited` bases: " + ", ".join(
        f"`{ns}` (body T{t}) x{c}" for (ns, t), c in inh_targets.most_common(10)
    ))
    P("")

    # ---------------- Section 5: Constant-Mutation Patterns ----------------
    P("## 5. Constant-Mutation Patterns Across Macro Calls")
    P("")
    P("Crystal macros frequently use top-level/type constants (`CONST = [] of ...` / `CONST = {} of ...`) as mutable macro-time registries across separate macro calls, then consume them in a `macro finished` hook:")
    P("- **Direct mutation**: syntactic `Path.[]=`, `Path.<<`, `Path.push`, `Path.[].<<`, `Path.[].[].<<`, `Path.[].[]=`, `Path.[].[].[]=`.")
    P("- **Indirect mutation**: macro indexes a constant (`Path.[]` / `Path.[].[]`) and mutates a local alias (`var.<<` / `var.[]=`), e.g. Marten's `names.reduce(MODEL_CALLBACKS[:create][:before]) { |arr, n| arr << ... }`.")
    P("- **Storage read**: `Path.[]`, `Path.each`, `Path.keys`, `Path.empty?`, `Path.size`, `Path.join`, etc.")
    P("")

    op_counts = collections.Counter()
    op_own = collections.Counter()
    op_def = collections.Counter()
    op_items = collections.defaultdict(set)
    for m in macros:
        for part, op in m["cmut"]["direct_ops"]:
            op_counts[op] += 1
            if part == "own":
                op_own[op] += 1
            else:
                op_def[op] += 1
            op_items[op].add(key_of(m))

    op_rows = [
        (f"`{op}`", cnt, op_own[op], op_def[op], len(op_items[op]))
        for op, cnt in op_counts.most_common()
    ]
    op_rows.append((
        "**TOTAL direct ops**",
        sum(op_counts.values()),
        sum(op_own.values()),
        sum(op_def.values()),
        len({k for s in op_items.values() for k in s}),
    ))
    table(["direct mutation op", "occurrences", "in own", "in deferred", "unique macros"], op_rows)

    direct_mut_macros = [m for m in macros if m["cmut"]["direct_ops"]]
    indirect_mut_macros = [m for m in macros if m["cmut"]["indirect"]]
    any_mut_macros = direct_mut_macros + indirect_mut_macros
    const_read_only_macros = [m for m in macros if m["cmut"]["read_ops"] and not m["cmut"]["direct_ops"] and not m["cmut"]["indirect"]]
    inline_direct_mut = [i for i in direct_inline_decl if i["cmut"]["direct_ops"]]

    direct_mut_keys = {key_of(m) for m in direct_mut_macros}
    indirect_mut_keys = {key_of(m) for m in indirect_mut_macros}
    any_mut_keys = direct_mut_keys | indirect_mut_keys

    decl_calls_direct_mut = [(c, m) for c, m, _ in decl_calls if key_of(m) in direct_mut_keys]
    decl_calls_indirect_mut = [(c, m) for c, m, _ in decl_calls if key_of(m) in indirect_mut_keys]
    decl_calls_any_mut = [(c, m) for c, m, _ in decl_calls if key_of(m) in any_mut_keys]

    P(f"- Unique macros with **direct** constant mutation: **{len(direct_mut_macros)}** ({sum(1 for m in direct_mut_macros if m['hook'])} hooks, {sum(1 for m in direct_mut_macros if not m['hook'])} non-hook)")
    P(f"- Unique macros with **indirect** constant-storage mutation (`Path.[]` + `var.<<`/`var.[]=`): **{len(indirect_mut_macros)}** ({sum(1 for m in indirect_mut_macros if m['hook'])} hooks, {sum(1 for m in indirect_mut_macros if not m['hook'])} non-hook)")
    P(f"- Total unique constant-mutating macros (direct + indirect): **{len(any_mut_macros)}** ({pct(len(any_mut_macros), len(macros))} of all macros)")
    P(f"- Constant-as-storage **read-only** macros (consumers, e.g. `finished` / `_finish_*` helpers): **{len(const_read_only_macros)}**")
    P(f"- Inline declaration macros (`in_def: false, nest: 0`) with direct constant mutation: **{len(inline_direct_mut)}**")
    P(f"- Resolved **declaration-position calls** hitting constant-mutating macros: **{len(decl_calls_any_mut)}** total ({len(decl_calls_direct_mut)} direct + {len(decl_calls_indirect_mut)} indirect) — **{pct(len(decl_calls_any_mut), len(decl_calls))}** of all decl calls, **{pct(len(decl_calls_any_mut), len(decl_calls_non_builtin))}** of non-Level-2 decl calls.")
    P("")

    cm_by_group = collections.defaultdict(lambda: [0, 0, 0, 0, 0])  # direct_m, indirect_m, hooks_mut, decl_calls_dir, decl_calls_ind
    for m in direct_mut_macros:
        cm_by_group[m["group"]][0] += 1
        if m["hook"]:
            cm_by_group[m["group"]][2] += 1
    for m in indirect_mut_macros:
        cm_by_group[m["group"]][1] += 1
        if m["hook"]:
            cm_by_group[m["group"]][2] += 1
    for c, m in decl_calls_direct_mut:
        cm_by_group[c["group"]][3] += 1
    for c, m in decl_calls_indirect_mut:
        cm_by_group[c["group"]][4] += 1

    cm_g_rows = [
        (g, v[0], v[1], v[0] + v[1], v[2], v[3], v[4], v[3] + v[4])
        for g, v in sorted(cm_by_group.items(), key=lambda kv: (-(kv[1][0] + kv[1][1]), -(kv[1][3] + kv[1][4]), kv[0]))
    ]
    table(
        ["group", "direct-mut macros", "indirect-mut macros", "total mut macros", "of which hooks", "decl calls (direct)", "decl calls (indirect)", "total mut decl calls"],
        cm_g_rows,
    )

    mut_call_counts = collections.Counter(key_of(m) for _, m in decl_calls_any_mut)
    top_mut_rows = []
    for k, cnt in mut_call_counts.most_common(15):
        m = m_by_key[k]
        kind_s = "direct" if k in direct_mut_keys else "indirect"
        ops_s = ", ".join(sorted({op for _, op in (m["cmut"]["direct_ops"] or m["cmut"]["var_mut_ops"])}))
        top_mut_rows.append((f"`{macro_label(m)}`", m["group"], f"{sp(m['path'])}:{m['line']}", kind_s, f"`{ops_s}`", cnt))
    table(["top constant-mutating macro", "group", "defined at", "kind", "ops", "decl calls"], top_mut_rows)

    # ---------------- Section 6: Unified Tier Breakdown ----------------
    P("## 6. Tier Breakdown (T0 / T1 / T2 / T3)")
    P("")
    P("Two complementary tier views are shown so numbers reconcile both with `aggregate.py` and with the declaration tier view:")
    P("- **Body-analysis tier (`aggregate.py`)**: T0 pure AST; T1 partial-DefMap reflection/constants; T2 `@def` / `instance_vars` / `typeof`; T3 direct `run` / `env` / `read_file` / `system` / backtick.")
    P("- **Declaration tier**: T0 pure AST; T1 partial-DefMap reflection/constants; T2 hooks (`inherited`/`included`/`extended`/`method_added`/`finished`/`method_missing`) + def-body/`instance_vars`; T3 `run` / ECR (including transitive wrappers like `ECR.def_to_s`, `ECR.render`, `Kemal.render`, `Ameba::Rule::Base.inherited`) / `env` / `read_file` / `system` / backtick.")
    P("")

    def tier_row(label, items, key_name="tier"):
        n = len(items)
        tc = collections.Counter(x[key_name] for x in items)
        return (label, n, fmt_cnt(tc[0], n), fmt_cnt(tc[1], n), fmt_cnt(tc[2], n), fmt_cnt(tc[3], n))

    def call_tier_row(label, call_pairs, key_name="tier"):
        n = len(call_pairs)
        tc = collections.Counter(m[key_name] for _, m in call_pairs)
        return (label, n, fmt_cnt(tc[0], n), fmt_cnt(tc[1], n), fmt_cnt(tc[2], n), fmt_cnt(tc[3], n))

    decl_nonhook_defkw = [m for m in macros if m["defines"] and not m["hook"]]
    decl_nonhook_called_only = [m for m in macros if not m["defines"] and not m["hook"] and key_of(m) in decl_called_keys]
    all_decl_macros = decl_nonhook_defkw + all_hooks + decl_nonhook_called_only

    P("### 6.1 Declaration Macros")
    P("")
    t_rows = [
        tier_row("Declaring non-hook macros (`defkw != []`) [body]", decl_nonhook_defkw, "tier"),
        tier_row("Declaring non-hook macros (`defkw != []`) [declaration]", decl_nonhook_defkw, "decl_tier"),
        tier_row("Hook macros (`hook == true`) [body]", all_hooks, "tier"),
        tier_row("Hook macros (`hook == true`) [declaration]", all_hooks, "decl_tier"),
        tier_row("Non-`defkw` macros called at decl-pos [declaration]", decl_nonhook_called_only, "decl_tier"),
        tier_row("**All declaration-relevant macros** [body]", all_decl_macros, "tier"),
        tier_row("**All declaration-relevant macros** [declaration]", all_decl_macros, "decl_tier"),
    ]
    table(["population", "n", "T0", "T1", "T2", "T3"], t_rows)

    P("### 6.2 Inline Declaration Macros (`in_def: false, nest: 0`)")
    P("")
    ti_rows = [
        tier_row("All inline decl macros (`in_def: false, nest: 0`)", direct_inline_decl, "tier"),
        tier_row("  - `flag?`/`compare_versions`-only `MacroIf` (flag-only)", [i for i in direct_inline_decl if i["onlyflag"]], "tier"),
        tier_row("  - Non-trivial inline decl macros (reflection-dependent)", nt_inlines, "tier"),
    ]
    table(["population", "n", "T0", "T1", "T2", "T3"], ti_rows)

    P("### 6.3 Declaration-Position Calls (`in_def: false, expr: false, nest: 0`) & Implicit Hook Triggers")
    P("")
    dc_pairs = [(c, m) for c, m, _ in decl_calls]
    dc_non_builtin_pairs = [(c, m) for c, m, _ in decl_calls_non_builtin]
    trig_as_body = [{"tier": tr[3], "decl_tier": tr[4]} for tr in implicit_triggers]
    tc_rows = [
        call_tier_row("All declaration-position calls [body]", dc_pairs, "tier"),
        call_tier_row("All declaration-position calls [declaration]", dc_pairs, "decl_tier"),
        call_tier_row("Non-built-in declaration calls [body]", dc_non_builtin_pairs, "tier"),
        call_tier_row("Non-built-in declaration calls [declaration]", dc_non_builtin_pairs, "decl_tier"),
        tier_row("Implicit hook triggers (`include`/`extend`/`inherit`) [body]", trig_as_body, "tier"),
        tier_row("Implicit hook triggers (`include`/`extend`/`inherit`) [declaration]", trig_as_body, "decl_tier"),
    ]
    # Combined non-built-in decl calls + implicit hook triggers (declaration tier)
    comb_items = [{"decl_tier": m["decl_tier"]} for _, m in dc_non_builtin_pairs] + trig_as_body
    tc_rows.append(tier_row("**Combined non-built-in decl calls + implicit hooks [declaration]**", comb_items, "decl_tier"))
    table(["population", "n", "T0", "T1", "T2", "T3"], tc_rows)

    # ---------------- Section 7: Key Shards ----------------
    P("## 7. Top Declaration Macro Patterns in Key Shards")
    P("")
    shard_summary = []
    for label, gtuple in KEY_SHARDS:
        gset = set(gtuple)
        n_files = sum(1 for f in files if f["group"] in gset)
        s_macros = [m for m in macros if m["group"] in gset]
        s_decl_m = [m for m in s_macros if m["defines"] and not m["hook"]]
        s_hooks = [m for m in s_macros if m["hook"]]
        s_inline = [i for i in direct_inline_decl if i["group"] in gset]
        s_inline_nt = [i for i in s_inline if not i["onlyflag"]]
        s_dcalls = [(c, m) for c, m, _ in decl_calls if c["group"] in gset]
        s_dcalls_non_builtin = [(c, m) for c, m in s_dcalls if not is_builtin_call(c)]
        s_trigs = [tr for tr in implicit_triggers if tr[1] in gset]
        s_cmut_m = [m for m in s_macros if m["cmut"]["direct_ops"] or m["cmut"]["indirect"]]
        s_cmut_c = [(c, m) for c, m in s_dcalls if key_of(m) in any_mut_keys]
        shard_summary.append((
            label, n_files, len(s_macros), len(s_decl_m), len(s_hooks),
            f"{len(s_inline)} ({len(s_inline_nt)} non-flag)",
            len(s_dcalls), len(s_dcalls_non_builtin), len(s_trigs),
            f"{len(s_cmut_m)} ({len(s_cmut_c)} calls)",
        ))
    table(
        ["shard", "files", "macros", "decl non-hook", "hooks", "inline decl", "decl calls", "non-built-in decl calls", "hook triggers", "const-mut macros (calls)"],
        shard_summary,
    )

    corpus_decl_cc = collections.Counter(key_of(m) for _, m, _ in decl_calls)

    for label, gtuple in KEY_SHARDS:
        gset = set(gtuple)
        P(f"### 7.{[x[0] for x in KEY_SHARDS].index(label) + 1} {label}")
        P("")
        s_dcalls = [(c, m) for c, m, _ in decl_calls if c["group"] in gset]
        # Separate shard-defined (non-stdlib, unless shard IS stdlib) vs stdlib-defined decl calls
        own_cc = collections.Counter()
        std_cc = collections.Counter()
        for c, m in s_dcalls:
            k = key_of(m)
            if m["group"] in gset:
                own_cc[k] += 1
            else:
                std_cc[k] += 1

        if own_cc:
            rows = []
            for k, cnt in own_cc.most_common(10):
                m = m_by_key[k]
                dkw = ", ".join(kw for kw in m["defkw"] if kw != "nested_macro") or "-"
                cm_tag = "const-mut" if k in any_mut_keys else ""
                why = "; ".join(sorted(set(m["reasons"][m["tier"]])))[:60] if m["tier"] else "-"
                if cm_tag and cm_tag not in why:
                    why = f"{cm_tag}; {why}" if why != "-" else cm_tag
                rows.append((f"`{macro_label(m)}`", f"{sp(m['path'])}:{m['line']}", cnt, f"T{m['decl_tier']}", dkw, why))
            table([f"top {label}-defined decl calls", "defined at", "decl calls", "tier", "defkw", "notes"], rows)
        else:
            P(f"- No direct declaration-position calls resolved via unaliased paths to {label}-defined non-hook macros.")
            P("")

        # Surface alias-qualified Athena patterns (`ADI.*`, `ASR::Serializable`, etc.) missed by extract.cr's alias-blind resolver.
        if label == "Athena":
            ath_alias_calls = collections.Counter(
                f"{c['recv']}.{c['name']}"
                for c in calls
                if c["group"] in gset and not c["in_def"] and not c["expr"] and c["nest"] == 0
                and c["recv"] in ("ADI", "ASR", "ACON")
            )
            ath_alias_incs = collections.Counter(
                inc["target"]
                for inc in incs
                if inc["group"] in gset and inc["target"].startswith(("ADI::", "ASR::", "ACON::"))
            )
            if ath_alias_calls:
                P("- Alias-qualified decl calls (`ADI`/`ASR`/`ACON`, unresolved because `extract.cr` does not record `alias`): "
                  + ", ".join(f"`{k}` x{v}" for k, v in ath_alias_calls.most_common(8)))
            if ath_alias_incs:
                P("- Alias-qualified `include`/`extend` triggers (unresolved due to `alias`): "
                  + ", ".join(f"`{k}` x{v}" for k, v in ath_alias_incs.most_common(6)))

        # Also list notable shard-defined declaring macros & hooks with 0 direct calls within this shard
        s_hooks = [m for m in macros if m["group"] in gset and m["hook"]]
        if s_hooks:
            hc = collections.Counter((m["name"], m["nest"] > 0) for m in s_hooks)
            h_desc = ", ".join(f"`{nm}`{' (nested)' if nst else ''} x{v}" for (nm, nst), v in hc.most_common())
            P(f"- Hooks defined in {label}: {h_desc}")
        s_trigs = [tr for tr in implicit_triggers if tr[1] in gset]
        if s_trigs:
            tc = collections.Counter((tr[0], tr[2]) for tr in s_trigs)
            P("- Top implicit hook triggers in " + label + ": " + ", ".join(
                f"{k} `{ns}` x{v}" for (k, ns), v in tc.most_common(6)
            ))
        if std_cc and label != "Crystal stdlib":
            P("- Top stdlib decl calls used in " + label + ": " + ", ".join(
                f"`{macro_label(m_by_key[k])}` x{cnt}" for k, cnt in std_cc.most_common(6)
            ))
        uncalled_decl = [
            m for m in macros
            if m["group"] in gset and not m["hook"] and (m["defines"] or key_of(m) in any_mut_keys) and key_of(m) not in own_cc
        ]
        if uncalled_decl:
            def fmt_uncalled(m):
                dk = ",".join(kw for kw in m["defkw"] if kw != "nested_macro") or "const-mut"
                cc_all = corpus_decl_cc[key_of(m)]
                extra = f"; {cc_all} corpus decl calls" if cc_all else ""
                return f"`{macro_label(m)}` ({dk}{extra})"
            sample = ", ".join(fmt_uncalled(m) for m in uncalled_decl[:8])
            more = f" (+{len(uncalled_decl) - 8} more)" if len(uncalled_decl) > 8 else ""
            P(f"- Other {label}-defined declaring/const-mut macros (0 direct decl calls within {label}): {sample}{more}")
        P("")

    print("\n".join(out))


if __name__ == "__main__":
    main()
