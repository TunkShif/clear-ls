"""Report aggregation, terminal tables, Markdown scorecards, and JSON diffing."""
import json
from typing import Any

from lsp_suite.assertions import ERROR, FAIL, PASS, PROTOCOL_FAIL, SKIP, UNSUPPORTED, UNSURE

ALL_STATUSES = (PASS, FAIL, UNSURE, UNSUPPORTED, ERROR, PROTOCOL_FAIL, SKIP)


def summarize_records(records: list[dict[str, Any]]) -> dict[str, int]:
    counts = {s: 0 for s in ALL_STATUSES}
    for r in records:
        st = r.get("status", ERROR)
        counts[st] = counts.get(st, 0) + 1
    counts["TOTAL"] = len(records)
    return counts


def collect_unsure(report: dict[str, Any]) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    for srv in report.get("servers", []):
        srv_name = srv["name"]
        for suite in srv.get("suites", []):
            for chk in suite.get("checks", []):
                if chk.get("status") == UNSURE:
                    out.append({
                        "server": srv_name,
                        "suite": suite["name"],
                        "check": chk["name"],
                        "method": chk["method"],
                        "detail": chk["detail"],
                        "context": chk.get("unsure_context"),
                    })
    return out


def format_terminal_report(report: dict[str, Any], *, verbose: bool = False) -> str:
    lines: list[str] = []
    servers = report.get("servers", [])
    for srv in servers:
        name = srv["name"]
        if srv.get("skipped_reason"):
            lines.append(f"=== {name}: SKIPPED ({srv['skipped_reason']}) ===")
            continue
        summary = srv["summary"]
        lines.append(
            f"=== {name} ===  "
            f"PASS={summary['PASS']}  FAIL={summary['FAIL']}  UNSURE={summary['UNSURE']}  "
            f"UNSUP={summary['UNSUPPORTED']}  ERR={summary['ERROR'] + summary['PROTOCOL_FAIL']}  "
            f"SKIP={summary['SKIP']}  ({summary['TOTAL']} checks, {srv['elapsed_s']:.2f}s)"
        )
        for suite in srv.get("suites", []):
            ss = suite["summary"]
            marker = "OK" if (ss["FAIL"] + ss["ERROR"] + ss["PROTOCOL_FAIL"]) == 0 else "FAIL"
            if suite.get("skipped_reason"):
                lines.append(f"  [SKIP] {suite['name']:18} ({suite['skipped_reason']})")
                continue
            lines.append(
                f"  [{marker:4}] {suite['name']:18} "
                f"pass={ss['PASS']:2d} fail={ss['FAIL']:2d} unsure={ss['UNSURE']:2d} "
                f"unsup={ss['UNSUPPORTED']:2d} err={ss['ERROR'] + ss['PROTOCOL_FAIL']:2d} "
                f"({suite['elapsed_s']:.2f}s)"
            )
            for chk in suite.get("checks", []):
                st = chk["status"]
                if verbose or st not in (PASS, SKIP):
                    lines.append(
                        f"         {st:13} {chk['name']:36} {chk['latency_ms']:6.1f}ms  {chk['detail']}"
                    )

    if len(servers) > 1:
        lines.append("")
        lines.append("--- Server Comparison ---")
        lines.append(format_markdown_table(report))
    return "\n".join(lines)


def format_markdown_table(report: dict[str, Any]) -> str:
    servers = report.get("servers", [])
    hdr = "| Server | PASS | FAIL | UNSURE | UNSUPPORTED | ERROR | SKIP | Total | Time (s) |"
    sep = "|---|---:|---:|---:|---:|---:|---:|---:|---:|"
    rows = [hdr, sep]
    for srv in servers:
        if srv.get("skipped_reason"):
            rows.append(f"| `{srv['name']}` | - | - | - | - | - | skipped: {srv['skipped_reason']} | - | - |")
            continue
        s = srv["summary"]
        err = s["ERROR"] + s["PROTOCOL_FAIL"]
        rows.append(
            f"| `{srv['name']}` | {s['PASS']} | {s['FAIL']} | {s['UNSURE']} | "
            f"{s['UNSUPPORTED']} | {err} | {s['SKIP']} | {s['TOTAL']} | {srv['elapsed_s']:.2f} |"
        )
    return "\n".join(rows)


def format_method_matrix(report: dict[str, Any]) -> str:
    """Formats a per-LSP-method conformance matrix across all servers in *report*."""
    servers = [srv for srv in report.get("servers", []) if not srv.get("skipped_reason")]
    if not servers:
        return "(no executed servers)"

    # Map server -> method -> list[status]
    per_server: dict[str, dict[str, list[str]]] = {}
    all_methods: set[str] = set()
    for srv in servers:
        m_map: dict[str, list[str]] = {}
        for suite in srv.get("suites", []):
            for chk in suite.get("checks", []):
                m = chk.get("method", "")
                if not m or m in ("lifecycle", "suite", "fixture", "nvim", "nvim:autotrigger"):
                    continue
                m_map.setdefault(m, []).append(chk["status"])
                all_methods.add(m)
        per_server[srv["name"]] = m_map

    def cell(statuses: list[str] | None) -> str:
        if not statuses:
            return "-"
        if all(st == UNSUPPORTED for st in statuses):
            return "UNSUPPORTED"
        errs = sum(st in (ERROR, PROTOCOL_FAIL) for st in statuses)
        fails = sum(st == FAIL for st in statuses)
        unsure = sum(st == UNSURE for st in statuses)
        passed = sum(st == PASS for st in statuses)
        total = len(statuses)
        if errs:
            return f"ERR ({passed}/{total})"
        if fails:
            return f"FAIL ({passed}/{total})"
        if unsure:
            return f"UNSURE ({passed}/{total})"
        return f"PASS ({passed}/{total})"

    srv_names = [s["name"] for s in servers]
    hdr = "| LSP Method | " + " | ".join(f"`{n}`" for n in srv_names) + " |"
    sep = "|---|" + "|".join(["---"] * len(srv_names)) + "|"
    rows = [hdr, sep]
    for method in sorted(all_methods):
        vals = [cell(per_server[n].get(method)) for n in srv_names]
        rows.append(f"| `{method}` | " + " | ".join(vals) + " |")

    # Footer summary: supported methods & fully-passing methods per server
    summary_vals = []
    for n in srv_names:
        m_map = per_server[n]
        supported = sum(1 for sts in m_map.values() if any(st != UNSUPPORTED for st in sts))
        passing = sum(1 for sts in m_map.values() if sts and all(st == PASS for st in sts))
        summary_vals.append(f"{passing}/{supported} passing ({supported}/{len(all_methods)} supported)")
    rows.append("| **Summary** | " + " | ".join(summary_vals) + " |")
    return "\n".join(rows)


def compare_reports(before_path: str, after_path: str) -> str:
    with open(before_path, encoding="utf-8") as f:
        before = json.load(f)
    with open(after_path, encoding="utf-8") as f:
        after = json.load(f)

    def index_checks(rep: dict[str, Any]) -> dict[tuple[str, str, str], str]:
        idx: dict[tuple[str, str, str], str] = {}
        for srv in rep.get("servers", []):
            for suite in srv.get("suites", []):
                for chk in suite.get("checks", []):
                    idx[(srv["name"], suite["name"], chk["name"])] = chk["status"]
        return idx

    b_idx = index_checks(before)
    a_idx = index_checks(after)
    regressions: list[str] = []
    improvements: list[str] = []
    changes: list[str] = []

    for key in sorted(set(b_idx) | set(a_idx)):
        old = b_idx.get(key, "MISSING")
        new = a_idx.get(key, "MISSING")
        if old == new:
            continue
        label = f"{key[0]}::{key[1]}::{key[2]}: {old} -> {new}"
        if old == PASS and new != PASS:
            regressions.append(label)
        elif old != PASS and new == PASS:
            improvements.append(label)
        else:
            changes.append(label)

    out = [f"=== Compare {before_path} -> {after_path} ==="]
    out.append(f"Regressions: {len(regressions)}  Improvements: {len(improvements)}  Other changes: {len(changes)}")
    for title, items in (("Regressions", regressions), ("Improvements", improvements), ("Other", changes)):
        if items:
            out.append(f"\n{title}:")
            for it in items:
                out.append(f"  - {it}")
    return "\n".join(out)
