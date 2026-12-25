#!/usr/bin/env python3
"""Random-position request sweep: internal errors, timeouts, slow answers.

    tools/bench/external.sh && python3 tools/bench/sweep.py [--seconds S] [--per-file N]

Opens files of tools/external/marten/src (or SWEEP_ROOT) in a random but
seeded order and sends hover, definition, completion, signature help,
highlights, prepareRename, implementation and prepareCallHierarchy at N
random identifier positions per file, until S seconds have passed.
Internal errors (-32603) and timeouts are listed with a location;
answers over 300 ms are counted per method. Exit status 1 on any
internal error or timeout.
"""
import argparse, glob, json, os, random, re, sys, time
from collections import Counter
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from lsp_client import Client, percentile, REPO

ap = argparse.ArgumentParser()
ap.add_argument("--root", default=os.environ.get("SWEEP_ROOT", os.path.join(REPO, "tools/external/marten")))
ap.add_argument("--seconds", type=int, default=150)
ap.add_argument("--per-file", type=int, default=15)
ap.add_argument("--seed", type=int, default=7)
ap.add_argument("--include-full", action="store_true", help="also run semanticTokens/full and inlayHint once per opened file")
ap.add_argument("--json", default=None, help="write JSON summary report to PATH")
args = ap.parse_args()
root = os.path.abspath(args.root)
if not os.path.isdir(root):
    sys.exit(f"{root} missing: run tools/bench/external.sh")

METHODS = ["hover", "definition", "completion", "signatureHelp", "documentHighlight",
           "prepareRename", "implementation", "prepareCallHierarchy"]
FULL_METHODS = ["semanticTokens/full", "inlayHint"] if args.include_full else []
ALL_METHODS = METHODS + FULL_METHODS
BUDGET_MS = 300
random.seed(args.seed)
c = Client(root)
files = sorted(glob.glob(os.path.join(root, "src/**/*.cr"), recursive=True))
random.shuffle(files)
errors, timeouts, slow = [], [], []
lat = {m: [] for m in ALL_METHODS}
n = 0
nfiles = 0
deadline = time.time() + args.seconds
for f in files:
    if time.time() > deadline:
        break
    nfiles += 1
    text = c.open(f)
    lines = text.split("\n")
    if args.include_full:
        uri = "file://" + f
        for fm, fparams in [
            ("semanticTokens/full", {"textDocument": {"uri": uri}}),
            ("inlayHint", {"textDocument": {"uri": uri},
                           "range": {"start": {"line": 0, "character": 0}, "end": {"line": len(lines), "character": 0}}}),
        ]:
            n += 1
            where = f"{fm} {os.path.relpath(f, root)}"
            t = time.time()
            try:
                r = c.request("textDocument/" + fm, fparams, timeout=30)
            except TimeoutError:
                timeouts.append(where)
                c.close()
                c = Client(root)
                c.open(f)
                continue
            ms = (time.time() - t) * 1000
            lat[fm].append(ms)
            if isinstance(r, dict) and r.get("code") == -32603:
                errors.append(f"{where}: {r.get('message', '')[:100]}")
            if ms > BUDGET_MS:
                slow.append((ms, where))
    words = [(i, m.start()) for i, l in enumerate(lines) for m in re.finditer(r"[A-Za-z_@]\w*", l)]
    for ln, ch in random.sample(words, min(args.per_file, len(words))):
        for m in METHODS:
            n += 1
            where = f"{m} {os.path.relpath(f, root)}:{ln + 1}:{ch}"
            t = time.time()
            try:
                r = c.request("textDocument/" + m, c.at(f, ln, ch), timeout=30)
            except TimeoutError:
                timeouts.append(where)
                c.close()
                c = Client(root)
                c.open(f)
                continue
            ms = (time.time() - t) * 1000
            lat[m].append(ms)
            if isinstance(r, dict) and r.get("code") == -32603:
                errors.append(f"{where}: {r.get('message', '')[:100]}")
            if ms > BUDGET_MS:
                slow.append((ms, where))
mem_stats = None
perf_stats = None
try:
    mem_stats = c.request("clearLs/memoryStats", {}, timeout=30)
    perf_stats = c.request("clearLs/perfStats", {}, timeout=30)
except Exception:
    pass
c.close()

print(f"{n} requests over {nfiles} files")
method_summary = {}
for m in ALL_METHODS:
    p50, p95, p99, mx = percentile(lat[m], 50), percentile(lat[m], 95), percentile(lat[m], 99), max(lat[m] or [0])
    method_summary[m] = {"n": len(lat[m]), "p50_ms": round(p50, 1), "p95_ms": round(p95, 1), "p99_ms": round(p99, 1), "max_ms": round(mx, 1)}
    print(f"  {m:22} p50 {p50:6.1f}ms  p95 {p95:6.1f}ms  p99 {p99:7.1f}ms  max {mx:7.0f}ms")
print(f"internal errors: {len(errors)}")
for e in errors[:20]:
    print("  " + e)
print(f"timeouts: {len(timeouts)}")
for e in timeouts[:20]:
    print("  " + e)
print(f"over {BUDGET_MS}ms: {len(slow)} {dict(Counter(w.split()[0] for _, w in slow))}")
for ms, w in sorted(slow, reverse=True)[:8]:
    print(f"  {ms:6.0f}ms {w}")
if args.json:
    os.makedirs(os.path.dirname(os.path.abspath(args.json)), exist_ok=True)
    with open(args.json, "w") as out:
        json.dump({
            "root": root,
            "requests": n,
            "files": nfiles,
            "methods": method_summary,
            "errors": errors,
            "timeouts": timeouts,
            "slow_count": len(slow),
            "memory_stats": mem_stats,
            "perf_stats": perf_stats,
        }, out, indent=2)
    print(f"saved {args.json}")
sys.exit(1 if errors or timeouts else 0)
