"""Protocol invariant validators and multi-server corpus audit fuzzer."""
import glob
import os
import random
import re
import time
from typing import Any

from lsp_client import Client, SUITE_CAPABILITIES, percentile, uri_for
from lsp_suite.assertions import METHOD_CAPABILITY
from lsp_suite.profiles import ServerProfile


def utf16_col(line: str, py_index: int) -> int:
    """Converts a Python 0-based str index in *line* to a 0-based UTF-16 code unit offset."""
    return len(line[:py_index].encode("utf-16-le")) // 2


def validate_range(rng: Any) -> str | None:
    if not isinstance(rng, dict):
        return f"range is not a dict: {type(rng).__name__}"
    start = rng.get("start")
    end = rng.get("end")
    if not isinstance(start, dict) or not isinstance(end, dict):
        return f"range missing start/end: {rng!r}"
    sl, sc = start.get("line"), start.get("character")
    el, ec = end.get("line"), end.get("character")
    if not all(isinstance(v, int) and not isinstance(v, bool) and v >= 0 for v in (sl, sc, el, ec)):
        return f"range has negative or non-int coords: {rng!r}"
    if (sl, sc) > (el, ec):
        return f"range start > end: {rng!r}"
    return None


def _validate_location_item(item: Any) -> str | None:
    if not isinstance(item, dict):
        return f"location item not dict: {type(item).__name__}"
    if "uri" in item and "range" in item:
        if not isinstance(item["uri"], str):
            return "location uri not str"
        return validate_range(item["range"])
    if "targetUri" in item and "targetRange" in item:
        if not isinstance(item["targetUri"], str):
            return "locationLink targetUri not str"
        if err := validate_range(item["targetRange"]):
            return err
        if "targetSelectionRange" in item:
            return validate_range(item["targetSelectionRange"])
        return None
    return f"unknown location shape: {sorted(item.keys())}"


def validate_response_invariants(method: str, result: Any) -> str | None:
    """Checks strict LSP 3.17 structural & range invariants on *result*."""
    if result is None:
        return None

    if method == "textDocument/hover":
        if not isinstance(result, dict) or "contents" not in result:
            return f"hover missing contents: {result!r}"[:120]
        if "range" in result and result["range"] is not None:
            return validate_range(result["range"])
        return None

    if method in (
        "textDocument/definition",
        "textDocument/declaration",
        "textDocument/typeDefinition",
        "textDocument/implementation",
        "textDocument/references",
    ):
        items = [result] if isinstance(result, dict) else result
        if not isinstance(items, list):
            return f"{method} expected list|Location|null, got {type(result).__name__}"
        for it in items:
            if err := _validate_location_item(it):
                return f"{method}: {err}"
        return None

    if method == "textDocument/documentHighlight":
        if not isinstance(result, list):
            return f"documentHighlight expected list, got {type(result).__name__}"
        for it in result:
            if not isinstance(it, dict):
                return "documentHighlight item not dict"
            if err := validate_range(it.get("range")):
                return f"documentHighlight: {err}"
        return None

    if method == "textDocument/completion":
        items = result.get("items") if isinstance(result, dict) else result
        if not isinstance(items, list):
            return f"completion expected list|CompletionList, got {type(result).__name__}"
        for it in items[:200]:
            if not isinstance(it, dict) or not isinstance(it.get("label"), str):
                return f"completion item missing str label: {it!r}"[:100]
            if isinstance(it.get("textEdit"), dict) and "range" in it["textEdit"]:
                if err := validate_range(it["textEdit"]["range"]):
                    return f"completion textEdit: {err}"
        return None

    if method == "textDocument/signatureHelp":
        if not isinstance(result, dict) or not isinstance(result.get("signatures"), list):
            return f"signatureHelp missing signatures list: {type(result).__name__}"
        return None

    if method == "textDocument/documentSymbol":
        if not isinstance(result, list):
            return f"documentSymbol expected list, got {type(result).__name__}"

        def check_syms(nodes: list[Any]) -> str | None:
            for n in nodes:
                if not isinstance(n, dict) or not isinstance(n.get("name"), str):
                    return f"documentSymbol missing name: {n!r}"[:100]
                if "range" in n:
                    if err := validate_range(n["range"]):
                        return f"documentSymbol {n['name']}: {err}"
                if "selectionRange" in n:
                    if err := validate_range(n["selectionRange"]):
                        return f"documentSymbol {n['name']} selectionRange: {err}"
                if "location" in n and isinstance(n["location"], dict):
                    if err := validate_range(n["location"].get("range")):
                        return f"documentSymbol {n['name']} location: {err}"
                if isinstance(n.get("children"), list):
                    if err := check_syms(n["children"]):
                        return err
            return None

        return check_syms(result)

    if method == "textDocument/foldingRange":
        if not isinstance(result, list):
            return f"foldingRange expected list, got {type(result).__name__}"
        for it in result:
            if not isinstance(it, dict):
                return "foldingRange item not dict"
            sl, el = it.get("startLine"), it.get("endLine")
            if not (isinstance(sl, int) and isinstance(el, int) and 0 <= sl <= el):
                return f"foldingRange bad bounds: {it!r}"
        return None

    if method == "textDocument/selectionRange":
        if not isinstance(result, list):
            return f"selectionRange expected list, got {type(result).__name__}"
        for sr in result:
            cur = sr
            depth = 0
            while cur is not None:
                if depth > 256:
                    return "selectionRange parent cycle detected"
                if not isinstance(cur, dict):
                    return "selectionRange node not dict"
                if err := validate_range(cur.get("range")):
                    return f"selectionRange: {err}"
                cur = cur.get("parent")
                depth += 1
        return None

    if method in ("textDocument/semanticTokens/full", "textDocument/semanticTokens/range"):
        if not isinstance(result, dict) or not isinstance(result.get("data"), list):
            return f"{method} missing data list"
        data = result["data"]
        if len(data) % 5 != 0:
            return f"{method} data length {len(data)} not divisible by 5"
        if any(not isinstance(v, int) or v < 0 for v in data[:500]):
            return f"{method} contains negative or non-int token data"
        return None

    if method == "textDocument/prepareRename":
        if not isinstance(result, dict):
            return f"prepareRename expected dict|null, got {type(result).__name__}"
        if "range" in result:
            return validate_range(result["range"])
        if "start" in result and "end" in result:
            return validate_range(result)
        return None

    if method == "textDocument/inlayHint":
        if not isinstance(result, list):
            return f"inlayHint expected list, got {type(result).__name__}"
        for h in result:
            if not isinstance(h, dict) or not isinstance(h.get("position"), dict):
                return f"inlayHint missing position: {h!r}"[:100]
        return None

    return None


POS_AUDIT_METHODS = [
    "textDocument/hover",
    "textDocument/definition",
    "textDocument/completion",
    "textDocument/signatureHelp",
    "textDocument/documentHighlight",
    "textDocument/prepareRename",
    "textDocument/implementation",
    "textDocument/prepareCallHierarchy",
]


def _sample_positions(lines: list[str], per_file: int, rng: random.Random) -> list[tuple[str, int, int]]:
    """Samples diverse positions: identifiers, comments, strings, blank/EOF."""
    buckets: dict[str, list[tuple[int, int]]] = {
        "ident": [],
        "comment": [],
        "string": [],
        "edge": [],
    }
    for i, line in enumerate(lines):
        stripped = line.lstrip()
        if not stripped:
            buckets["edge"].append((i, 0))
            continue
        if stripped.startswith("#"):
            buckets["comment"].append((i, utf16_col(line, len(line) - len(stripped) + min(2, len(stripped)))))
            continue
        if m_str := re.search(r'"([^"\\#]{2,})"', line):
            buckets["string"].append((i, utf16_col(line, m_str.start() + 2)))
        for m in re.finditer(r"[A-Za-z_@]\w*", line):
            buckets["ident"].append((i, utf16_col(line, m.start())))
        # Past-EOL edge sample on a few lines
        if i % 25 == 0:
            buckets["edge"].append((i, utf16_col(line, len(line)) + 5))
    if lines:
        buckets["edge"].append((len(lines) - 1, utf16_col(lines[-1], len(lines[-1]))))

    chosen: list[tuple[str, int, int]] = []
    # Guarantee coverage of comments, strings, and edges when available.
    for kind, quota in (("comment", 2), ("string", 2), ("edge", 2)):
        pool = buckets[kind]
        if pool:
            for ln, ch in rng.sample(pool, min(quota, len(pool))):
                chosen.append((kind, ln, ch))
    rem = max(1, per_file - len(chosen))
    if buckets["ident"]:
        for ln, ch in rng.sample(buckets["ident"], min(rem, len(buckets["ident"]))):
            chosen.append(("ident", ln, ch))
    return chosen


def run_corpus_audit(
    profile: ServerProfile,
    root: str,
    *,
    seconds: float = 20.0,
    per_file: int = 12,
    seed: int = 7,
    include_edits: bool = True,
) -> dict[str, Any]:
    """Fuzzes *profile* against real `.cr` files under *root*, checking protocol invariants."""
    root = os.path.realpath(root)
    src_glob = os.path.join(root, "src", "**", "*.cr")
    files = sorted(glob.glob(src_glob, recursive=True))
    if not files:
        files = sorted(glob.glob(os.path.join(root, "**", "*.cr"), recursive=True))
    rng = random.Random(seed)
    rng.shuffle(files)

    t_start = time.perf_counter()
    deadline = time.time() + seconds
    client = Client(
        root,
        cmd=profile.build_cmd(),
        env=profile.build_env(),
        init_options=profile.init_options,
        capabilities=SUITE_CAPABILITIES,
    )

    supported_pos = [
        m for m in POS_AUDIT_METHODS if client.supports(METHOD_CAPABILITY[m])
    ]
    supported_doc = [
        m
        for m in (
            "textDocument/documentSymbol",
            "textDocument/foldingRange",
            "textDocument/semanticTokens/full",
        )
        if client.supports(METHOD_CAPABILITY[m])
    ]

    latencies: dict[str, list[float]] = {m: [] for m in supported_pos + supported_doc}
    internal_errors: list[str] = []
    timeouts: list[str] = []
    violations: list[str] = []
    crashes: list[str] = []
    n_requests = 0
    n_files = 0
    n_edits = 0
    n_cancels = 0

    def restart_client() -> Client:
        nonlocal client
        client.close()
        client = Client(
            root,
            cmd=profile.build_cmd(),
            env=profile.build_env(),
            init_options=profile.init_options,
            capabilities=SUITE_CAPABILITIES,
        )
        return client

    try:
        for fpath in files:
            if time.time() > deadline:
                break
            n_files += 1
            rel = os.path.relpath(fpath, root)
            text = client.open(fpath)
            lines = text.splitlines()

            # Document-level invariants once per opened file.
            td = {"textDocument": {"uri": uri_for(fpath)}}
            for dm in supported_doc:
                n_requests += 1
                try:
                    msg, ms = client.request_raw(dm, td, timeout=20.0)
                    latencies[dm].append(ms)
                    if "error" in msg:
                        if msg["error"].get("code") == -32603:
                            internal_errors.append(f"{dm} {rel}: {msg['error'].get('message', '')[:100]}")
                    elif err := validate_response_invariants(dm, msg.get("result")):
                        violations.append(f"{dm} {rel}: {err}")
                except TimeoutError:
                    timeouts.append(f"{dm} {rel}")
                    restart_client()
                    client.open(fpath, text)
                except EOFError as exc:
                    crashes.append(f"{dm} {rel}: {exc}")
                    restart_client()
                    client.open(fpath, text)

            # Positional probes across identifiers, comments, strings, and edges.
            for kind, ln, ch in _sample_positions(lines, per_file, rng):
                if time.time() > deadline:
                    break
                for pm in supported_pos:
                    n_requests += 1
                    where = f"{pm} [{kind}] {rel}:{ln + 1}:{ch}"
                    try:
                        msg, ms = client.request_raw(pm, client.at(fpath, ln, ch), timeout=20.0)
                        latencies[pm].append(ms)
                        if "error" in msg:
                            code = msg["error"].get("code")
                            if code == -32603:
                                internal_errors.append(f"{where}: {msg['error'].get('message', '')[:100]}")
                        elif err := validate_response_invariants(pm, msg.get("result")):
                            violations.append(f"{where}: {err}")
                    except TimeoutError:
                        timeouts.append(where)
                        restart_client()
                        client.open(fpath, text)
                    except EOFError as exc:
                        crashes.append(f"{where}: {exc}")
                        restart_client()
                        client.open(fpath, text)

            # Unsaved broken-syntax edit + cancel probe + restore (in-memory only).
            if include_edits and lines and time.time() <= deadline:
                n_edits += 1
                broken = text + "\n# audit broken\ndef __audit_broken(x :\n  x.\n"
                client.change(fpath, broken)
                if "textDocument/hover" in supported_pos:
                    rid = client.send_request("textDocument/hover", client.at(fpath, len(lines) + 2, 4))
                    client.cancel(rid)
                    n_cancels += 1
                    try:
                        client.wait(rid, timeout=15.0)
                    except (TimeoutError, EOFError) as exc:
                        crashes.append(f"cancel after broken edit {rel}: {exc}")
                        restart_client()
                        client.open(fpath, text)
                        continue
                client.change(fpath, text)
            client.close_doc(fpath)
    finally:
        client.close()

    method_stats = {
        m: {
            "n": len(vals),
            "p50_ms": round(percentile(vals, 50), 1),
            "p95_ms": round(percentile(vals, 95), 1),
            "max_ms": round(max(vals), 1) if vals else 0.0,
        }
        for m, vals in sorted(latencies.items())
    }
    return {
        "server": profile.name,
        "root": root,
        "elapsed_s": round(time.perf_counter() - t_start, 2),
        "files": n_files,
        "requests": n_requests,
        "unsaved_edits": n_edits,
        "cancellations": n_cancels,
        "internal_errors": internal_errors,
        "timeouts": timeouts,
        "violations": violations,
        "crashes": crashes,
        "method_stats": method_stats,
        "ok": not (internal_errors or timeouts or violations or crashes),
    }


def format_audit_report(res: dict[str, Any]) -> str:
    status = "OK" if res["ok"] else "FAIL"
    lines = [
        f"=== LSP Audit [{status}] server={res['server']} root={os.path.basename(res['root'])} ===",
        f"files={res['files']} requests={res['requests']} unsaved_edits={res['unsaved_edits']} "
        f"cancels={res['cancellations']} elapsed={res['elapsed_s']}s",
        f"internal_errors={len(res['internal_errors'])} timeouts={len(res['timeouts'])} "
        f"violations={len(res['violations'])} crashes={len(res['crashes'])}",
    ]
    for m, st in res["method_stats"].items():
        lines.append(
            f"  {m:34} n={st['n']:4d}  p50={st['p50_ms']:6.1f}ms  p95={st['p95_ms']:6.1f}ms  max={st['max_ms']:6.1f}ms"
        )
    for label, items in (
        ("Internal errors", res["internal_errors"]),
        ("Timeouts", res["timeouts"]),
        ("Protocol violations", res["violations"]),
        ("Crashes", res["crashes"]),
    ):
        if items:
            lines.append(f"\n{label}:")
            for it in items[:20]:
                lines.append(f"  - {it}")
    return "\n".join(lines)
