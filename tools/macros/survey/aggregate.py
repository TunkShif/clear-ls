#!/usr/bin/env python3
"""Aggregate records.jsonl (from ./extract) into the survey tables.

Usage: python3 aggregate.py RECORDS CRYSTAL_SRC CORPUS_DIR

CRYSTAL_SRC and CORPUS_DIR only shorten the paths in the report.
"""
import json, sys, collections, re, os

SRC = sys.argv[2].rstrip("/") + "/" if len(sys.argv) > 2 else None
CORP = sys.argv[3].rstrip("/") + "/" if len(sys.argv) > 3 else None

def short(p):
    if SRC:
        p = p.replace(SRC, "src/")
    if CORP:
        p = p.replace(CORP, "")
    return p

# ---------------- classification rules ----------------
# Type-graph reflection: answerable from parsed declarations (class/module/def/
# annotation/constant declarations), with no type inference.
T1_METHODS = {
    "resolve", "resolve?", "ancestors", "superclass", "type_vars", "methods",
    "constants", "constant", "has_constant?", "annotation", "annotations", 
    "subclasses", "all_subclasses", "has_method?", "abstract?", "module?", "class?",
    "struct?", "union?", "union_types", "nilable?", "instance_vars", "class_vars",
    "overrides?", "private?", "public?", "visibility", "instance", "class", "instance_vars",
    "size_type", "keys_type", "parse_type", "type_var", "has_inner_pointers?",
    "includers", "generic_args", 
}
# names that only mean type reflection when the receiver is clearly a type
T1_ON_TYPE = {"name", "includes?", "<", "<=", ">", ">=", "==", "!=", "class", "instance",
              "size", "methods", "annotation", "annotations", "keys", "type_vars"}
T3_FUNCS = {"run", "read_file", "read_file?", "env", "system", "`", "file_exists?"}
BUILTIN_CONSTS = {"Crystal::VERSION", "Crystal::LLVM_VERSION", "Crystal::DESCRIPTION",
                  "Crystal::HOST_TRIPLE", "Crystal::TARGET_TRIPLE", "Crystal::BUILD_COMMIT",
                  "Crystal::BUILD_DATE", "Crystal::PATH", "Crystal::LIBRARY_PATH", "Crystal::LIBRARY_RPATH"}
# AST node class names used as `x.is_a?(StringLiteral)` etc. are filtered by the extractor.

def typeish_recv(rk):
    return rk.startswith("@type") or rk.startswith("@top_level") or rk == "Path" or \
        rk.split(".")[-1] in ("resolve", "resolve?", "superclass", "ancestors", "type_vars",
                               "subclasses", "all_subclasses", "union_types", "instance",
                               "class", "parse_type", "type")  # `x.type` is ambiguous (ivar.type is a TypeNode, TypeDeclaration.type is a Path)

def classify(feats_list, methods_list, paths_list, in_def=False):
    """Return (tier, reasons). feats/methods/paths are lists from own+deferred parts."""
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
    names = collections.Counter()
    for rk, n in methods:
        if n == "instance_vars":
            # the compiler only fills instance_vars once ivar types are known, which
            # is only guaranteed inside a method body (expanded after typing)
            reasons[2].append("instance_vars" + (" in def body" if in_def else " (expands into a def body)"))
        elif n in T1_METHODS:
            reasons[1].append(("@type." if rk.startswith("@type") else ".") + n)
        elif n in T1_ON_TYPE and typeish_recv(rk):
            reasons[1].append(rk.split(".")[0] + "." + n)
        elif rk == "Path" and n in ("[]", "[]=", "<<", "each", "size", "keys", "values", "has_key?", "includes?", "empty?", "map", "select", "find", "push", "first", "last", "each_with_index", "reject", "any?", "dig"):
            reasons[1].append("constant-as-storage Path." + n)
    if f.get("@type"):
        reasons[1].append("@type")
    if f.get("@top_level"):
        reasons[1].append("@top_level")
    if f.get("type_cmp"):
        reasons[1].append("type comparison")
    tparams = [p for p in paths if re.fullmatch(r"[A-Z][A-Z0-9]?", p)]
    if tparams:
        # a generic type parameter: its value comes from the instantiation, which
        # inside a def body is decided by type inference of the receiver
        reasons[2 if in_def else 1].append("generic type param " + tparams[0])
    other_paths = [p for p in paths if p not in BUILTIN_CONSTS and p not in tparams]
    if other_paths:
        reasons[1].append("constant/type path " + other_paths[0])
    tier = max([t for t in (3, 2, 1) if reasons[t]] or [0])
    return tier, reasons

def parts(r):
    return ([r["own"]["feat"], r["deferred"]["feat"]],
            [r["own"]["methods"], r["deferred"]["methods"]],
            [r["own"]["paths"], r["deferred"]["paths"]])

# ---------------- load ----------------
path = sys.argv[1] if len(sys.argv) > 1 else "records.jsonl"
files, macros, inlines, calls, rfails, types_, incs, defs_ = [], [], [], [], [], [], [], []
for line in open(path):
    r = json.loads(line)
    k = r["k"]
    if k == "file": files.append(r)
    elif k == "macro": macros.append(r)
    elif k == "inline": inlines.append(r)
    elif k == "call": calls.append(r)
    elif k == "reparse_fail": rfails.append(r)
    elif k == "type": types_.append(r)
    elif k in ("include", "extend"): incs.append(r)
    elif k == "def": defs_.append(r)

out = []
P = out.append
GROUP_ORDER = lambda g: (0 if g == "stdlib" else 1 if g == "compiler" else 2, g)

def table(header, rows):
    P("| " + " | ".join(header) + " |")
    P("|" + "|".join("---" for _ in header) + "|")
    for row in rows:
        P("| " + " | ".join(str(x) for x in row) + " |")
    P("")

# ---------------- corpus ----------------
P("## Corpus")
fc = collections.Counter(); ff = collections.Counter(); mc = collections.Counter()
for f in files:
    fc[f["group"]] += 1
    if not f["ok"]: ff[f["group"]] += 1
for m in macros: mc[m["group"]] += 1
table(["group", "files", "parse failures", "macro defs"],
      [(g, fc[g], ff[g], mc[g]) for g in sorted(fc, key=GROUP_ORDER)] +
      [("TOTAL", sum(fc.values()), sum(ff.values()), len(macros))])
for f in files:
    if not f["ok"]:
        P(f"- parse failure: {short(f['path'])}: {f['err'][:100]}")
P(f"\nMacro bodies / `{{% if %}}` branches that could not be re-rendered+re-parsed (nested defs/calls inside them are missed): {len(rfails)}")
P("")

# ---------------- A: macro definitions ----------------
def bucket(g):
    return "stdlib" if g == "stdlib" else "compiler" if g == "compiler" else "shards"

for m in macros:
    fl, ml, pl = parts(m)
    m["tier"], m["reasons"] = classify(fl, ml, pl)
    m["tier_own"], _ = classify(fl[:1], ml[:1], pl[:1])
    m["feat"] = collections.Counter(); m["feat"].update(fl[0]); m["feat"].update(fl[1])
    m["defines"] = bool(m["defkw"])

P("## A. Macro definitions")
P("### A1. Tier per macro (tier over own + deferred code; `own` = only code run at this macro's expansion)")
rows = []
for b in ("stdlib", "compiler", "shards", "ALL"):
    ms = [m for m in macros if b == "ALL" or bucket(m["group"]) == b]
    c = collections.Counter(m["tier"] for m in ms)
    co = collections.Counter(m["tier_own"] for m in ms)
    rows.append((b, len(ms)) + tuple(f"{c[t]} ({100*c[t]//max(1,len(ms))}%)" for t in range(4)) +
                (" / ".join(str(co[t]) for t in range(4)),))
table(["group", "macros", "T0", "T1", "T2", "T3", "own-only T0/T1/T2/T3"], rows)

P("### A2. Feature use (number of macros using the feature at least once)")
feat_names = [("@type", "@type"), ("@def", "@def"), ("@caller", "@caller"), ("@top_level", "@top_level"),
              ("if", "{% if/unless %}"), ("for", "{% for %}"), ("assign", "macro var assignment"),
              ("freshvar", "%fresh var"), ("verbatim", "verbatim"), ("escaped", "escaped \\{{ }}"),
              ("yield", "{{ yield }}"), ("block.body", "block.body"), ("raise", "raise"), ("warning", "warning"),
              ("run", "run"), ("env", "env"), ("read_file", "read_file"), ("system", "system"), ("`", "backtick"),
              ("flag?", "flag?"), ("skip_file", "skip_file"), ("compare_versions", "compare_versions"),
              ("parse_type", "parse_type"), ("typeof", "typeof in macro code"), ("debug", "debug")]
rows = []
for key, label in feat_names:
    cnt = collections.Counter(bucket(m["group"]) for m in macros if m["feat"].get(key))
    rows.append((label, cnt["stdlib"], cnt["compiler"], cnt["shards"], sum(cnt.values())))
nm = collections.Counter(bucket(m["group"]) for m in macros if "nested_macro" in m["defkw"])
rows.append(("nested macro definition", nm["stdlib"], nm["compiler"], nm["shards"], sum(nm.values())))
nn = collections.Counter(bucket(m["group"]) for m in macros if m.get("nest", 0) > 0)
rows.append(("(is itself nested in a macro)", nn["stdlib"], nn["compiler"], nn["shards"], sum(nn.values())))
table(["feature", "stdlib", "compiler", "shards", "total"], rows)

P("### A3. Shape: declaring vs expression macros, hooks")
rows = []
for b in ("stdlib", "compiler", "shards", "ALL"):
    ms = [m for m in macros if b == "ALL" or bucket(m["group"]) == b]
    d = sum(1 for m in ms if m["defines"]); h = sum(1 for m in ms if m["hook"])
    rows.append((b, len(ms), d, len(ms) - d, h))
table(["group", "macros", "declaring (body has def/class/getter/include/...)", "expression-only", "hooks"], rows)
hk = collections.Counter(m["name"] for m in macros if m["hook"])
P("Hooks: " + ", ".join(f"{k} {v}" for k, v in hk.most_common()))
P("")
P("Tier by shape (ALL):")
rows = []
for label, pred in (("declaring", lambda m: m["defines"] and not m["hook"]),
                    ("expression-only", lambda m: not m["defines"] and not m["hook"]),
                    ("hooks", lambda m: m["hook"])):
    ms = [m for m in macros if pred(m)]
    c = collections.Counter(m["tier"] for m in ms)
    rows.append((label, len(ms)) + tuple(c[t] for t in range(4)))
table(["shape", "n", "T0", "T1", "T2", "T3"], rows)

P("### A4. Inline macro code in normal code (`{{ }}`/`{% %}` outside macro defs)")
for i in inlines:
    fl, ml, pl = parts(i)
    i["tier"], i["reasons"] = classify(fl, ml, pl, in_def=i["in_def"])
    i["onlyflag"] = set(fl[0]) <= {"if", "unless", "flag?", "compare_versions"} and \
        all(n in ("flag?", "compare_versions", ">=", "<", ">", "<=", "==", "!=", "&&", "||", "!") for _, n in ml[0]) and not fl[1]
rows = []
for b in ("stdlib", "compiler", "shards"):
    for where in (False, True):
        xs = [i for i in inlines if bucket(i["group"]) == b and i["in_def"] == where]
        c = collections.Counter(i["tier"] for i in xs)
        rows.append((b, "in def body" if where else "type/top level", len(xs),
                     sum(1 for i in xs if i["onlyflag"])) + tuple(c[t] for t in range(4)))
table(["group", "position", "n", "flag?/compare_versions only", "T0", "T1", "T2", "T3"], rows)

def reason_key(x):
    x = re.sub(r"^(constant/type path|generic type param) .*", r"\1", x)
    x = re.sub(r"^\w+\.(?=[a-z_]+[?!]?$)", ".", x)
    return x

P("### A5. What puts macros / inline code into T1-T3 (reason frequency; one item can have several)")
rows = []
for t in (1, 2, 3):
    for label, xs in (("macro defs", macros), ("inline code", inlines)):
        rc = collections.Counter()
        for x in xs:
            if x["tier"] >= t:
                for r_ in set(reason_key(y) for y in x["reasons"][t]): rc[r_] += 1
        rows.append((f"T{t}", label, ", ".join(f"{k} {v}" for k, v in rc.most_common(10))))
table(["tier", "where", "top reasons (count of items)"], rows)

# ---------------- B: call sites ----------------
by_name = collections.defaultdict(list)
for m in macros:
    if not m["hook"]:
        by_name[m["name"]].append(m)

def arity_ok(m, c):
    if c["npos"] < m["req"] - c["nnamed"]: return False
    if m["max"] != -1 and c["npos"] > m["max"]: return False
    return True

def vis_groups(g):
    return (g,) if g == "stdlib" else (g, "stdlib")

# Declared type graph (from parsed class/module/include/extend only).
TYPES = collections.defaultdict(dict)   # group -> name -> {"kind", "supers": set}
for t in types_:
    d = TYPES[t["group"]].setdefault(t["name"], {"kind": t["kind"], "supers": set()})
    if t["super"]: d["supers"].add((t["super"].lstrip(":"), t["outer"]))
    if t["kind"] != "module": d["kind"] = t["kind"]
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
    parts = ns.split("::") if ns else []
    return ["::".join(parts[:i]) for i in range(len(parts), -1, -1)]

def lookup_type(x, from_ns, group):
    x = re.sub(r"\(.*", "", x)
    for g in vis_groups(group):
        for pre in chain(from_ns):
            full = f"{pre}::{x}" if pre else x
            if full in TYPES[g]: return g, full
    last = x.split("::")[-1]
    for g in vis_groups(group):
        for full in SUFFIX[g].get(last, ()):
            if full.endswith(x): return g, full
    return None

_anc = {}
def ancestors(full, group):
    key = (full, group)
    if key in _anc: return _anc[key]
    _anc[key] = [full]
    out, seen, todo = [], set(), [full]
    while todo:
        t = todo.pop(0)
        if t in seen: continue
        seen.add(t); out.append(t)
        kind = None
        for g in vis_groups(group):
            d = TYPES[g].get(t)
            if not d: continue
            kind = kind or d["kind"]
            for sup, outer in d["supers"]:
                r = lookup_type(sup, outer, group)
                if r: todo.append(r[1])
        if kind in ("class",) and "Reference" not in seen: todo.append("Reference")
        if kind == "struct" and "Value" not in seen: todo.append("Value")
        if kind in ("class", "struct") and "Object" not in seen: todo.append("Object")
    _anc[key] = out
    return out

MAC_BY = collections.defaultdict(list)  # (ns, name) -> macros
for m in macros:
    if not m["hook"]:
        MAC_BY[(m["ns"], m["name"])].append(m)
NAMES = {m["name"] for m in macros}

def visible(m, group):
    return m["group"] in vis_groups(group)

def resolve_call(c):
    """Return (macro, how) or None. how: recv / scope / name-only."""
    if c["name"] not in NAMES: return None
    g = c["group"]
    def pick(scopes):
        for sc in scopes:
            ms = [m for m in MAC_BY.get((sc, c["name"]), ()) if visible(m, g) and arity_ok(m, c)]
            if ms: return max(ms, key=lambda m: m["tier"])
        return None
    if c["recv"]:
        r = lookup_type(c["recv"].lstrip(":"), c["ns"], g)
        if not r: return None
        m = pick(ancestors(r[1], g))
        return (m, "recv") if m else None
    scopes = []
    for pre in chain(c["ns"]):
        for a in ancestors(pre, g):
            if a not in scopes: scopes.append(a)
    m = pick(scopes)
    if m: return m, "scope"
    # name-only fallback: same group only, and only when no def with that name exists
    if c["name"] in DEFS[g] or c["name"] in DEFS["stdlib"]: return None
    ms = [m for m in macros if m["name"] == c["name"] and not m["hook"] and m["group"] == g and arity_ok(m, c)]
    if ms: return max(ms, key=lambda m: m["tier"]), "name-only"
    return None

resolved = []
for c in calls:
    r = resolve_call(c)
    if r: resolved.append((c, r[0], r[1]))
how = collections.Counter(h for _, _, h in resolved)

P("## B. Macro call sites (approximate name resolution)")
P(f"Calls with no receiver or a constant receiver: {len(calls)}; resolved to a collected macro: {len(resolved)} "
  f"(via constant receiver + its declared ancestors {how['recv']}, via lexical scope + declared ancestors {how['scope']}, "
  f"name-only fallback {how['name-only']}).")
P("")
rows = []
for scope in ("direct", "inside macro bodies"):
    for b in ("stdlib", "compiler", "shards"):
        xs = [(c, m) for c, m, _ in resolved if bucket(c["group"]) == b and ((c["nest"] == 0) == (scope == "direct"))]
        for pos in (True, False):
            ys = [(c, m) for c, m in xs if c["expr"] == pos]
            t = collections.Counter(m["tier"] for _, m in ys)
            rows.append((scope, b, "expression" if pos else "statement", len(ys)) + tuple(t[i] for i in range(4)))
table(["calls from", "caller group", "position", "calls", "→T0", "→T1", "→T2", "→T3"], rows)
P("Totals (direct calls only):")
rows = []
for pos in (True, False):
    ys = [m for c, m, _ in resolved if c["nest"] == 0 and c["expr"] == pos]
    t = collections.Counter(m["tier"] for m in ys)
    rows.append(("expression" if pos else "statement", len(ys)) + tuple(f"{t[i]} ({100*t[i]//max(1,len(ys))}%)" for i in range(4)))
table(["position", "calls", "→T0", "→T1", "→T2", "→T3"], rows)

P("Expression-position direct calls by target macro shape:")
rows = []
for label, pred in (("expression-only macro", lambda m: not m["defines"]), ("declaring macro", lambda m: m["defines"])):
    ys = [m for c, m, _ in resolved if c["nest"] == 0 and c["expr"] and pred(m)]
    t = collections.Counter(m["tier"] for m in ys)
    rows.append((label, len(ys)) + tuple(t[i] for i in range(4)))
table(["target", "calls", "→T0", "→T1", "→T2", "→T3"], rows)

# ---------------- C ----------------
P("## C1. Top 30 macro methods used inside macro code (macro defs + inline code, own + deferred)")
mc_ = collections.Counter(); rkc = collections.defaultdict(collections.Counter)
for r in macros + inlines:
    for part in ("own", "deferred"):
        for rk, n in r[part]["methods"]:
            mc_[n] += 1
            k = rk.split(".")[0] if rk else "(none)"
            if rk.startswith("@type."): k = "@type." + rk.split(".")[1]
            elif "." in rk: k = "…." + rk.split(".")[-1]
            rkc[n][k] += 1
table(["#", "method", "count", "main receivers"],
      [(i + 1, f"`{n}`", c, ", ".join(f"{k} {v}" for k, v in rkc[n].most_common(3)))
       for i, (n, c) in enumerate(mc_.most_common(30))])

P("## C2. Top 20 macros by (resolved, direct) call count")
cc = collections.Counter(); key2m = {}
for c, m, _ in resolved:
    if c["nest"] != 0: continue
    k = (m["path"], m["line"]); cc[k] += 1; key2m[k] = m
ec = collections.Counter((m["path"], m["line"]) for c, m, _ in resolved if c["nest"] == 0 and c["expr"])
table(["#", "macro", "defined at", "calls", "expr-position", "tier", "why"],
      [(i + 1, f"`{(key2m[k]['ns'] + '.') if key2m[k]['ns'] else ''}{key2m[k]['name']}`",
        f"{short(k[0])}:{k[1]}", n, ec[k], f"T{key2m[k]['tier']}",
        "; ".join(sorted(set(key2m[k]["reasons"][key2m[k]["tier"]])))[:80] or "-")
       for i, (k, n) in enumerate(cc.most_common(20))])

# ---------------- examples ----------------
NEX = 15
P("## Examples per tier")
for t in range(4):
    P(f"### T{t}")
    ms = [m for m in macros if m["tier"] == t]
    # prefer variety: one per (group, name), sort by call count then spread groups
    seen = set(); picks = []
    ms.sort(key=lambda m: (-cc[(m["path"], m["line"])], m["group"]))
    groups_used = collections.Counter()
    for m in ms:
        key = m["name"] if t < 2 else (m["name"], m["path"])
        if key in seen or groups_used[m["group"]] >= (4 if t < 2 else 9): continue
        seen.add(key); groups_used[m["group"]] += 1; picks.append(m)
        if len(picks) >= NEX: break
    for m in picks:
        why = "; ".join(sorted(set(m["reasons"][t])))[:110] if t else \
            "features: " + ", ".join(sorted(k for k in m["feat"] if k not in ("path",)))[:90]
        P(f"- `{m['name']}` {short(m['path'])}:{m['line']} (calls {cc[(m['path'], m['line'])]}) — {why}")
    P("")

print("\n".join(out))

# ---------------- extra detail ----------------
extra = []
only_type_name = [m for m in macros if m["tier"] == 1 and set(reason_key(y) for y in m["reasons"][1]) <= {"@type", "@type.name"} and m["feat"].get("@type_nameish")]
extra.append(f"Macros in T1 only because of `{{{{@type}}}}` / `@type.name` / `.stringify` (printing the type name): {len(only_type_name)}")
iv = [m for m in macros if any(n == "instance_vars" for part in ("own", "deferred") for _, n in m[part]["methods"])]
extra.append(f"Macro defs that call `instance_vars` (classified T2): {len(iv)}: " +
             ", ".join(f"{m['name']} {short(m['path'])}:{m['line']}" for m in iv[:8]))
st = [m for m in macros if m["tier"] == 1 and all(reason_key(y).startswith(("constant-as-storage", "constant/type path")) for y in m["reasons"][1])]
extra.append(f"Macros in T1 only via constants (constant values / constants used as mutable macro-time storage): {len(st)}")
print("\n## Extra\n" + "\n".join("- " + e for e in extra))

# Implicit hook "calls": `include M` where M defines `macro included`, and
# `class X < Y` where Y (or an ancestor) defines `macro inherited`.
hooks_by = collections.defaultdict(list)
for m in macros:
    if m["name"] in ("included", "inherited", "extended"):
        hooks_by[(m["ns"], m["name"])].append(m)
hk = collections.Counter(); hk_ex = collections.Counter()
for inc in incs:
    if inc["k"] != "include": continue
    r = lookup_type(inc["target"].lstrip(":"), inc["ns"], inc["group"])
    if r and (ms := hooks_by.get((r[1], "included"))):
        t = max(m["tier"] for m in ms); hk[("include", t)] += 1; hk_ex[(r[1], t)] += 1
for t_ in types_:
    if not t_["super"]: continue
    r = lookup_type(t_["super"].lstrip(":"), t_["outer"], t_["group"])
    if not r: continue
    ms = [m for a in ancestors(r[1], t_["group"]) for m in hooks_by.get((a, "inherited"), ())]
    if ms:
        t = max(m["tier"] for m in ms); hk[("inherit", t)] += 1
print("\n## Implicit hook triggers (approximate; reopened classes counted once per declaration)")
for kind in ("include", "inherit"):
    print(f"- {kind}: " + ", ".join(f"T{t} {hk[(kind, t)]}" for t in range(4)))
print("- most-included hook modules: " + ", ".join(f"{n} (T{t}) {c}" for (n, t), c in hk_ex.most_common(8)))
