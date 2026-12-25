#!/usr/bin/env python3
"""clear-ls macro expansions vs the compiler (issue #25).

    tools/macros/diff/run.py [--only PROGRAM,...] [--show N] [OUT_DIR]

Takes every macro call in value position from the macro survey (issue #25
section 4: `records.jsonl` from tools/macros/survey/run.sh, resolved with
the survey's own approximate rules), then for each call compares

  * the expansion: clear-ls's macro evaluator (bin/probes/macro_sites)
    vs the compiler (tools/macros/diff/compiler_sites, the first-level
    expansion `crystal tool expand` prints). Both texts are parsed and
    printed by the compiler's parser and `__temp_N` is renumbered, so
    layout and comments do not count.
  * the type of the call: clear-ls inference vs the compiler's type of
    the call (one per instantiation of the enclosing def).

The compiler only types code a program reaches, so each call belongs to
a program: the compiler itself (stdlib and compiler calls; Linux flags)
or the spec files of a corpus shard (its `spec/**/*_spec.cr`, after
`shards install`). Calls the compiler never types are counted apart.

Needs: tools/macros/survey/fetch.sh + run.sh, `shards install` in each
corpus shard, tools/macros/diff/build.sh, `make bin/probes/macro_sites`.
Writes OUT_DIR (default tools/macros/diff/out/): `sites-*.jsonl`,
`compiler-*.jsonl`, `clear-ls-*.jsonl`, `results-*.jsonl` (one joined
record per call), `results.jsonl` (all programs) and `report.txt` (also
printed; covers every program with results, so `--only` refreshes one).
"""
import argparse, collections, contextlib, io, json, os, re, runpy, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
HERE = os.path.join(ROOT, "tools", "macros", "diff")
SURVEY = os.path.join(ROOT, "tools", "macros", "survey")
CORPUS = os.path.join(SURVEY, "corpus")
PROBE = os.path.join(ROOT, "bin", "probes", "macro_sites")

ap = argparse.ArgumentParser()
ap.add_argument("--only", help="comma-separated program names (crystal, or a corpus directory)")
ap.add_argument("--show", type=int, default=8, help="examples per mismatch kind (default 8)")
ap.add_argument("out", nargs="?", default=os.path.join(HERE, "out"))
opts = ap.parse_args()
OUT = os.path.abspath(opts.out)
DRIVER = os.path.join(HERE, "out", "compiler_sites")
os.makedirs(OUT, exist_ok=True)
CRYSTAL_PATH = subprocess.run(["crystal", "env", "CRYSTAL_PATH"], capture_output=True, text=True, check=True).stdout.strip()
SRC = os.path.realpath(CRYSTAL_PATH.split(":")[-1])


def short(p):
    return p.replace(SRC + "/", "src/").replace(CORPUS + "/", "")


# ---- 1. value-position macro calls, from the survey ------------------------
def survey_calls():
    argv = sys.argv
    sys.argv = ["aggregate.py", os.path.join(SURVEY, "out", "records.jsonl"), SRC, CORPUS]
    try:
        with contextlib.redirect_stdout(io.StringIO()):
            g = runpy.run_path(os.path.join(SURVEY, "aggregate.py"))
    finally:
        sys.argv = argv
    out = []
    for c, m, how in g["resolved"]:
        if c["nest"] != 0 or not c["expr"]:
            continue
        if "col" not in c:
            sys.exit("records.jsonl has no `col`: re-run tools/macros/survey/run.sh")
        out.append({"path": c["path"], "line": c["line"], "col": c["col"], "group": c["group"],
                    "macro": f"{m['ns'] + '.' if m['ns'] else ''}{m['name']}", "tier": m["tier"],
                    "how": how, "text_name": c["name"]})
    return out


# ---- 2. programs --------------------------------------------------------------
def crystal_program():
    """The compiler itself: a project whose main requires the compiler,
    with the compiler's shards (tools/macros/diff/lib) as its lib/."""
    d = os.path.join(OUT, "work", "crystal")
    os.makedirs(os.path.join(d, "src"), exist_ok=True)
    with open(os.path.join(d, "shard.yml"), "w") as f:
        f.write("name: crystal_program\nversion: 0.1.0\n")
    with open(os.path.join(d, "src", "main.cr"), "w") as f:
        f.write('require "compiler/crystal"\n')
    lib = os.path.join(d, "lib")
    if not os.path.islink(lib):
        os.symlink(os.path.join(HERE, "lib"), lib)
    return {"name": "crystal", "root": d, "entries": [os.path.join(d, "src", "main.cr")],
            "flags": ["-Di_know_what_im_doing"]}


# Spec directories left out: they need shards only the upstream monorepo
# has (Athena console's DI bundle).
SPEC_EXCLUDE = {"athena-framework--console": ["spec/bundle/"]}


def shard_program(name):
    d = os.path.join(CORPUS, name)
    skip = [os.path.join(d, x) for x in SPEC_EXCLUDE.get(name, [])]
    specs = sorted(os.path.join(dp, f) for dp, _, fs in os.walk(os.path.join(d, "spec"))
                   for f in fs if f.endswith("_spec.cr") and not any(os.path.join(dp, f).startswith(x) for x in skip))
    if not specs:
        return None
    entry = os.path.join(OUT, "work", f"{name}_specs.cr")
    os.makedirs(os.path.dirname(entry), exist_ok=True)
    with open(entry, "w") as f:
        # `require` takes no absolute paths.
        f.writelines(f'require "./{os.path.relpath(s, os.path.dirname(entry))}"\n' for s in specs)
    return {"name": name, "root": d, "entries": [entry], "flags": []}


def program_of(group):
    return "crystal" if group in ("stdlib", "compiler") else group


# ---- 3. run both sides ----------------------------------------------------------
def jsonl(path):
    with open(path) as f:
        # `{% puts %}` in compiled code also writes to stdout.
        return [json.loads(l) for l in f if l.startswith('{"id"')]


def jsonl_all(path):
    with open(path) as f:
        return [json.loads(l) for l in f if l.strip()]


def run_program(prog, sites):
    name = prog["name"]
    sp = os.path.join(OUT, f"sites-{name}.jsonl")
    with open(sp, "w") as f:
        for s in sites:
            f.write(json.dumps({k: s[k] for k in ("id", "path", "line", "col")}) + "\n")
    env = dict(os.environ, CRYSTAL_PATH=CRYSTAL_PATH)
    cp = os.path.join(OUT, f"compiler-{name}.jsonl")
    with open(sp) as i, open(cp, "w") as o:
        r = subprocess.run([DRIVER, "sites", *prog["flags"], *prog["entries"]], stdin=i, stdout=o,
                           stderr=subprocess.PIPE, text=True, env=env, cwd=prog["root"])
    comp_err = None
    if r.returncode != 0:
        comp_err = (r.stderr.strip().splitlines() or ["?"])[-1][:300]
    lp = os.path.join(OUT, f"clear-ls-{name}.jsonl")
    with open(sp) as i, open(lp, "w") as o:
        r2 = subprocess.run([PROBE, prog["root"]], stdin=i, stdout=o, stderr=subprocess.PIPE, text=True)
    if r2.returncode != 0:
        print(f"!! macro_sites failed for {name}: {r2.stderr.strip()[-500:]}", file=sys.stderr)
    comp = {} if comp_err else {j["id"]: j for j in jsonl(cp)}
    cls = {j["id"]: j for j in jsonl(lp)}
    # Normalize clear-ls expansions with the compiler's parser, like the
    # compiler side.
    texts = [{"id": i, "text": j["expansion"]} for i, j in cls.items() if j.get("expansion") is not None]
    norm = {}
    if texts:
        r3 = subprocess.run([DRIVER, "normalize"], input="".join(json.dumps(t) + "\n" for t in texts),
                            capture_output=True, text=True, env=env)
        norm = {j["id"]: j for j in map(json.loads, r3.stdout.splitlines())}
    return comp_err, comp, cls, norm


# ---- 4. classify ------------------------------------------------------------------
def classify(s, comp_err, comp, cls, norm):
    c, l = comp.get(s["id"]), cls.get(s["id"], {"status": "probe-missing", "type": "?"})
    rec = dict(s, cls_status=l["status"], cls_type=l.get("type", "?"), cls_failure=l.get("failure"))
    if comp_err:
        rec["kind"] = "compile error"
        return rec
    rec["comp_types"] = c["types"]
    rec["comp_expansions"] = c["expansions"]
    if not c["found"]:
        rec["kind"] = "compiler: not a macro call" if c["plain"] else "compiler: not typed"
        return rec
    # Expansion.
    if l["status"] != "ok":
        rec["expansion"] = "clear-ls failed" if l["status"] == "fail" else f"clear-ls: {l['status']}"
    else:
        n = norm.get(s["id"], {})
        rec["cls_expansion"] = n.get("text")
        if n.get("text") is None:
            rec["expansion"] = "clear-ls text does not parse"
            rec["parse_error"] = n.get("error")
        elif n["text"] in c["expansions"]:
            rec["expansion"] = "same"
        else:
            rec["expansion"] = "different"
    # Type.
    ct, lt = c["types"], rec["cls_type"]
    if len(ct) == 1 and lt == ct[0]:
        rec["type"] = "same"
    elif len(ct) == 1 and re.sub(r"\+", "", ct[0]) == lt:
        # `Shape+`: the compiler's virtual type (Shape or a subclass);
        # clear-ls has no such spelling.
        rec["type"] = "same but virtual (T+)"
    elif lt == "?":
        rec["type"] = "clear-ls unknown"
    elif len(ct) > 1:
        rec["type"] = "same as one instantiation" if lt in ct else "different (several instantiations)"
    else:
        rec["type"] = "different"
    rec["kind"] = "compared"
    return rec


# ---- main -----------------------------------------------------------------------------
calls = survey_calls()
for i, c in enumerate(calls):
    c["id"] = i
    c["program"] = program_of(c["group"])
by_prog = collections.defaultdict(list)
for c in calls:
    by_prog[c["program"]].append(c)
only = set(opts.only.split(",")) if opts.only else None

results, skipped = [], collections.Counter()
for pname in sorted(by_prog, key=lambda p: (p != "crystal", p)):
    if only and pname not in only:
        continue
    prog = crystal_program() if pname == "crystal" else shard_program(pname)
    if prog is None:
        skipped[pname] += len(by_prog[pname])
        continue
    print(f"-- {pname}: {len(by_prog[pname])} calls", file=sys.stderr, flush=True)
    comp_err, comp, cls, norm = run_program(prog, by_prog[pname])
    if comp_err:
        print(f"   compile error: {comp_err}", file=sys.stderr)
    with open(os.path.join(OUT, f"results-{pname}.jsonl"), "w") as f:
        for s in by_prog[pname]:
            r = classify(s, comp_err, comp, cls, norm)
            r["compile_error"] = comp_err
            f.write(json.dumps(r) + "\n")

# The report covers every program with results, also from earlier runs
# (`--only` reruns one program and keeps the others).
for pname in by_prog:
    rp = os.path.join(OUT, f"results-{pname}.jsonl")
    if os.path.exists(rp):
        results.extend(jsonl_all(rp))
with open(os.path.join(OUT, "results.jsonl"), "w") as f:
    for r in results:
        f.write(json.dumps(r) + "\n")

# ---- 5. report ----------------------------------------------------------------------
rep = io.StringIO()
P = lambda *a: print(*a, file=rep)


def pct(n, d):
    return f"{n} ({100 * n / d:.0f}%)" if d else str(n)


def table(header, rows):
    P("| " + " | ".join(header) + " |")
    P("|" + "|".join("---" for _ in header) + "|")
    for r in rows:
        P("| " + " | ".join(str(x) for x in r) + " |")
    P()


P(f"# Macro expansions: clear-ls vs compiler (Crystal {subprocess.run(['crystal', 'env', 'CRYSTAL_VERSION'], capture_output=True, text=True).stdout.strip()})")
P()
P(f"Value-position macro calls from the survey: {len(calls)}; in this run: {len(results)}"
  + (f"; skipped (no spec files): {sum(skipped.values())}" if skipped else ""))
P()
P("## Per program")
rows = []
for pname in sorted({r["program"] for r in results}, key=lambda p: (p != "crystal", p)):
    rs = [r for r in results if r["program"] == pname]
    cmp_ = [r for r in rs if r["kind"] == "compared"]
    err = rs[0]["compile_error"]
    rows.append((pname, len(rs), "compile error" if err else len(cmp_),
                 sum(r["kind"] == "compiler: not typed" for r in rs),
                 sum(r["kind"] == "compiler: not a macro call" for r in rs),
                 pct(sum(r.get("expansion") == "same" for r in cmp_), len(cmp_)),
                 pct(sum(r.get("type") == "same" for r in cmp_), len(cmp_))))
table(["program", "calls", "compared", "not typed by compiler", "not a macro call", "same expansion", "same type"], rows)

cmp_ = [r for r in results if r["kind"] == "compared"]
P(f"## Compared calls: {len(cmp_)}")
P()
both = sum(r["expansion"] == "same" and r["type"] == "same" for r in cmp_)
P(f"Same expansion and same type: {pct(both, len(cmp_))}")
P()
for key, title in (("expansion", "Expansion"), ("type", "Type")):
    cnt = collections.Counter(r[key] for r in cmp_)
    table([title, "calls"], [(k, pct(v, len(cmp_))) for k, v in cnt.most_common()])

P("## By tier (survey tier of the target macro)")
rows = []
for t in sorted({r["tier"] for r in cmp_}):
    rs = [r for r in cmp_ if r["tier"] == t]
    rows.append((f"T{t}", len(rs), pct(sum(r["expansion"] == "same" for r in rs), len(rs)),
                 pct(sum(r["type"] == "same" for r in rs), len(rs))))
table(["tier", "compared", "same expansion", "same type"], rows)

P("## By macro (compared calls, most calls first)")
rows = []
bym = collections.defaultdict(list)
for r in cmp_:
    bym[(r["macro"], r["program"])].append(r)
for (m, p), rs in sorted(bym.items(), key=lambda kv: -len(kv[1]))[:40]:
    exp_bad = collections.Counter(r["expansion"] for r in rs if r["expansion"] != "same")
    typ_bad = collections.Counter(r["type"] for r in rs if r["type"] != "same")
    rows.append((m, p, len(rs), pct(len(rs) - sum(exp_bad.values()), len(rs)),
                 pct(len(rs) - sum(typ_bad.values()), len(rs)),
                 "; ".join(f"{k} {v}" for k, v in (exp_bad + typ_bad).most_common(3)) or "-"))
table(["macro", "program", "calls", "same expansion", "same type", "top differences"], rows)

P("## clear-ls expansion failures (by message)")
fails = collections.Counter(re.sub(r" at .*", "", r["cls_failure"] or r["cls_status"]) for r in cmp_
                            if r["expansion"] not in ("same", "different"))
table(["failure", "calls"], fails.most_common(25))


def loc(r):
    return f"{short(r['path'])}:{r['line']}:{r['col']}"


def clip(t, n=300):
    t = (t or "").replace("\n", "⏎ ")
    return t if len(t) <= n else t[:n] + "…"


P("## Examples")
for title, pred in (
    ("Different expansion", lambda r: r["expansion"] == "different"),
    ("clear-ls text does not parse", lambda r: r["expansion"] == "clear-ls text does not parse"),
    ("Different type (same expansion)", lambda r: r["expansion"] == "same" and r["type"].startswith("different")),
    ("Unknown type (same expansion)", lambda r: r["expansion"] == "same" and r["type"] == "clear-ls unknown"),
    ("Different type (expansion differs or failed)", lambda r: r["expansion"] != "same" and r["type"].startswith("different")),
):
    xs = [r for r in cmp_ if pred(r)]
    P(f"### {title}: {len(xs)}")
    P()
    seen = collections.Counter()
    for r in xs:
        seen[r["macro"]] += 1
        if seen[r["macro"]] > 2 or sum(seen.values()) > opts.show * 2:
            continue
        if sum(min(v, 2) for v in seen.values()) > opts.show:
            break
        P(f"- `{r['macro']}` at {loc(r)}")
        if r["expansion"] == "different":
            P(f"  - compiler: `{clip(r['comp_expansions'][0])}`")
            P(f"  - clear-ls: `{clip(r.get('cls_expansion'))}`")
        if r["expansion"] == "clear-ls text does not parse":
            P(f"  - parse error: {r.get('parse_error')}")
        if r["type"] != "same":
            P(f"  - type: compiler `{' / '.join(r['comp_types'])}`, clear-ls `{r['cls_type']}`")
        if r["cls_failure"]:
            P(f"  - clear-ls failure: {short(r['cls_failure'])}")
    P()

text = rep.getvalue()
with open(os.path.join(OUT, "report.txt"), "w") as f:
    f.write(text)
print(text)
