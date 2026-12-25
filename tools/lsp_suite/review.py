"""Optional cached AI/human adjudication pass for Stage-2 UNSURE items.

Keeps deterministic Stage-0/Stage-1 scores strictly separated from
adjudicated verdicts (`PASS_AI`, `PARTIAL_AI`, `FAIL_AI`), keyed by a
content hash so identical cases are reviewed once and can be audited or
overridden in plain JSON.
"""
from collections import Counter
import hashlib
import json
import os
import re
import subprocess
import time
from typing import Any

AI_VERDICTS = ("PASS_AI", "PARTIAL_AI", "FAIL_AI")

RUBRIC = (
    "You are adjudicating an ambiguous Crystal Language Server Protocol (LSP) test result.\n"
    "Compare the server's raw LSP response against the expected semantic intent (ignoring "
    "harmless formatting/markdown/type-spelling differences like `T?` vs `T | Nil` or leading `::`).\n"
    "Respond ONLY with a single JSON object:\n"
    '  {"verdict": "PASS_AI" | "PARTIAL_AI" | "FAIL_AI", "reason": "<one concise sentence>"}\n'
    "Verdict rules:\n"
    "- PASS_AI: Semantically equivalent to the expected intent.\n"
    "- PARTIAL_AI: Partially helpful or incomplete (e.g. missing type info or narrower/wider approximation).\n"
    "- FAIL_AI: Wrong type, wrong symbol, or clearly incorrect answer."
)


def adjudication_key(unsure_item: dict[str, Any]) -> str:
    ctx = unsure_item.get("context") or {}
    payload = {
        "server": unsure_item.get("server", ""),
        "method": unsure_item.get("method", ""),
        "expected": ctx.get("expected"),
        "raw_response": ctx.get("raw_response"),
        "snippet": ctx.get("snippet", ""),
    }
    blob = json.dumps(payload, sort_keys=True, ensure_ascii=False).encode("utf-8")
    return hashlib.sha256(blob).hexdigest()[:16]


def build_review_prompt(unsure_item: dict[str, Any]) -> str:
    ctx = unsure_item.get("context") or {}
    parts = [
        RUBRIC,
        "",
        f"Server: {unsure_item.get('server')}",
        f"Suite / Check: {unsure_item.get('suite')} :: {unsure_item.get('check')}",
        f"LSP Method: {unsure_item.get('method')}",
        f"Deterministic mismatch reason: {ctx.get('reason') or unsure_item.get('detail')}",
    ]
    if ctx.get("snippet"):
        parts.extend(["", "Crystal source snippet:", "```crystal", str(ctx["snippet"]), "```"])
    if ctx.get("position"):
        parts.append(f"Cursor position: {ctx['position']}")
    parts.extend([
        "",
        f"Expected intent: {json.dumps(ctx.get('expected'), ensure_ascii=False)}",
        f"Raw server response: {json.dumps(ctx.get('raw_response'), ensure_ascii=False)}",
    ])
    return "\n".join(parts)


def load_cache(path: str | None) -> dict[str, dict[str, Any]]:
    if not path or not os.path.isfile(path):
        return {}
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    return data if isinstance(data, dict) else {}


def save_cache(path: str, cache: dict[str, dict[str, Any]]) -> None:
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(cache, f, indent=2, sort_keys=True)


def _extract_verdict_json(text: str) -> dict[str, Any]:
    """Parses the first JSON object containing `verdict` from reviewer output."""
    text = text.strip()
    try:
        obj = json.loads(text)
        if isinstance(obj, dict) and obj.get("verdict") in AI_VERDICTS:
            return obj
    except json.JSONDecodeError:
        pass
    for m in re.finditer(r"\{[^{}]*\}", text, flags=re.S):
        try:
            obj = json.loads(m.group(0))
            if isinstance(obj, dict) and obj.get("verdict") in AI_VERDICTS:
                return obj
        except json.JSONDecodeError:
            continue
    raise ValueError(f"Reviewer output did not contain valid verdict JSON: {text[:160]!r}")


def export_unsure_jsonl(
    report: dict[str, Any],
    cache: dict[str, dict[str, Any]],
    out_path: str,
) -> int:
    """Writes uncached UNSURE items + prompts to *out_path* JSONL. Returns count exported."""
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    exported = 0
    seen_keys: set[str] = set()
    with open(out_path, "w", encoding="utf-8") as f:
        for item in report.get("unsure_queue", []):
            key = adjudication_key(item)
            if key in cache or key in seen_keys:
                continue
            seen_keys.add(key)
            rec = {
                "key": key,
                "server": item.get("server"),
                "suite": item.get("suite"),
                "check": item.get("check"),
                "method": item.get("method"),
                "context": item.get("context"),
                "prompt": build_review_prompt(item),
            }
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
            exported += 1
    return exported


def import_verdicts_jsonl(
    in_path: str,
    cache: dict[str, dict[str, Any]],
    cache_path: str,
    *,
    report: dict[str, Any] | None = None,
) -> int:
    """Imports `{key, verdict, reason}` JSONL records into *cache* and saves."""
    item_by_key = {adjudication_key(it): it for it in (report or {}).get("unsure_queue", [])}
    imported = 0
    now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    with open(in_path, encoding="utf-8") as f:
        for line_no, raw in enumerate(f, 1):
            raw = raw.strip()
            if not raw:
                continue
            obj = json.loads(raw)
            key = obj.get("key")
            verdict = obj.get("verdict")
            reason = str(obj.get("reason", "")).strip()
            if not isinstance(key, str) or verdict not in AI_VERDICTS:
                raise ValueError(f"{in_path}:{line_no}: expected key and verdict in {AI_VERDICTS}")
            src_item = item_by_key.get(key) or {}
            ctx = src_item.get("context") or {}
            cache[key] = {
                "verdict": verdict,
                "reason": reason,
                "server": obj.get("server") or src_item.get("server"),
                "suite": obj.get("suite") or src_item.get("suite"),
                "check": obj.get("check") or src_item.get("check"),
                "method": obj.get("method") or src_item.get("method"),
                "expected": obj.get("expected", ctx.get("expected")),
                "raw_response": obj.get("raw_response", ctx.get("raw_response")),
                "reviewed_at": now,
            }
            imported += 1
    save_cache(cache_path, cache)
    return imported


def run_review_cmd(
    report: dict[str, Any],
    cache: dict[str, dict[str, Any]],
    cache_path: str,
    cmd: str,
) -> int:
    """Runs *cmd* on each uncached UNSURE prompt (via stdin) and caches valid verdicts."""
    reviewed = 0
    now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    for item in report.get("unsure_queue", []):
        key = adjudication_key(item)
        if key in cache:
            continue
        prompt = build_review_prompt(item)
        proc = subprocess.run(
            cmd,
            shell=True,
            input=prompt,
            capture_output=True,
            text=True,
            timeout=120,
        )
        if proc.returncode != 0:
            raise RuntimeError(f"review command failed (rc={proc.returncode}): {proc.stderr[:200]}")
        parsed = _extract_verdict_json(proc.stdout)
        ctx = item.get("context") or {}
        cache[key] = {
            "verdict": parsed["verdict"],
            "reason": str(parsed.get("reason", "")).strip(),
            "server": item.get("server"),
            "suite": item.get("suite"),
            "check": item.get("check"),
            "method": item.get("method"),
            "expected": ctx.get("expected"),
            "raw_response": ctx.get("raw_response"),
            "reviewed_at": now,
        }
        reviewed += 1
        save_cache(cache_path, cache)
    return reviewed


def format_adjudicated_report(
    report: dict[str, Any],
    cache: dict[str, dict[str, Any]],
) -> str:
    """Renders deterministic scores separately alongside AI-reviewed UNSURE verdicts."""
    by_server: dict[str, Counter[str]] = {}
    notes: list[str] = []

    for item in report.get("unsure_queue", []):
        srv = item.get("server", "?")
        key = adjudication_key(item)
        entry = cache.get(key)
        c = by_server.setdefault(srv, Counter())
        if entry and entry.get("verdict") in AI_VERDICTS:
            v = entry["verdict"]
            c[v] += 1
            notes.append(
                f"  - [{v:10}] {srv}::{item.get('suite')}::{item.get('check')} ({key}): {entry.get('reason', '')}"
            )
        else:
            c["UNREVIEWED"] += 1
            notes.append(
                f"  - [UNREVIEWED] {srv}::{item.get('suite')}::{item.get('check')} ({key}): {item.get('detail', '')}"
            )

    lines = [
        "| Server | Det. PASS | Det. FAIL | Det. UNSURE | AI PASS | AI PARTIAL | AI FAIL | Unreviewed |",
        "|---|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for srv in report.get("servers", []):
        if srv.get("skipped_reason"):
            continue
        name = srv["name"]
        s = srv["summary"]
        c = by_server.get(name, Counter())
        lines.append(
            f"| `{name}` | {s['PASS']} | {s['FAIL']} | {s['UNSURE']} | "
            f"{c['PASS_AI']} | {c['PARTIAL_AI']} | {c['FAIL_AI']} | {c['UNREVIEWED']} |"
        )
    if notes:
        lines.append("\nUNSURE Adjudications:")
        lines.extend(notes)
    return "\n".join(lines)


def suggest_normalizer_rules(cache: dict[str, dict[str, Any]]) -> str:
    """Lists recurring PASS_AI patterns that may be candidates for Stage-1 normalizers."""
    groups: Counter[tuple[str, str]] = Counter()
    examples: dict[tuple[str, str], str] = {}
    for entry in cache.values():
        if entry.get("verdict") != "PASS_AI":
            continue
        method = str(entry.get("method") or "")
        exp = json.dumps(entry.get("expected"), sort_keys=True, ensure_ascii=False)
        key = (method, exp)
        groups[key] += 1
        examples.setdefault(key, str(entry.get("raw_response"))[:90])

    if not groups:
        return "No cached PASS_AI adjudications yet."
    lines = ["Candidate Stage-1 normalizer graduations (from cached PASS_AI):"]
    for (method, exp), count in groups.most_common(15):
        lines.append(f"  - {count}x {method} expected={exp}  sample={examples[(method, exp)]!r}")
    return "\n".join(lines)
