"""Tiered (Stage 0 / Stage 1 / Stage 2) LSP assertions and SuiteSession harness."""
from dataclasses import dataclass
from enum import StrEnum
import os
import sys
import time
from typing import Any

TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if TOOLS_DIR not in sys.path:
    sys.path.insert(0, TOOLS_DIR)

from lsp_client import (  # noqa: E402
    Client,
    apply_text_edits,
    extract_workspace_edits,
    path_for,
    uri_for,
)
from lsp_suite.types_norm import (  # noqa: E402
    extract_hover_text,
    hover_mentions_type,
    normalize_completion_label,
)

class Verdict(StrEnum):
    PASS = "PASS"
    FAIL = "FAIL"
    UNSUPPORTED = "UNSUPPORTED"
    ERROR = "ERROR"
    PROTOCOL_FAIL = "PROTOCOL_FAIL"
    UNSURE = "UNSURE"
    SKIP = "SKIP"


# Verdict constants
PASS = Verdict.PASS
FAIL = Verdict.FAIL
UNSUPPORTED = Verdict.UNSUPPORTED
ERROR = Verdict.ERROR
PROTOCOL_FAIL = Verdict.PROTOCOL_FAIL
UNSURE = Verdict.UNSURE
SKIP = Verdict.SKIP

# Map LSP method -> server capability key(s)
METHOD_CAPABILITY: dict[str, str] = {
    "textDocument/hover": "hoverProvider",
    "textDocument/definition": "definitionProvider",
    "textDocument/declaration": "declarationProvider",
    "textDocument/typeDefinition": "typeDefinitionProvider",
    "textDocument/implementation": "implementationProvider",
    "textDocument/references": "referencesProvider",
    "textDocument/documentHighlight": "documentHighlightProvider",
    "textDocument/completion": "completionProvider",
    "textDocument/signatureHelp": "signatureHelpProvider",
    "textDocument/inlayHint": "inlayHintProvider",
    "textDocument/documentSymbol": "documentSymbolProvider",
    "workspace/symbol": "workspaceSymbolProvider",
    "workspaceSymbol/resolve": "workspaceSymbolProvider.resolveProvider",
    "textDocument/semanticTokens/full": "semanticTokensProvider",
    "textDocument/semanticTokens/full/delta": "semanticTokensProvider.full.delta",
    "textDocument/semanticTokens/range": "semanticTokensProvider.range",
    "textDocument/rename": "renameProvider",
    "textDocument/prepareRename": "renameProvider",
    "textDocument/codeAction": "codeActionProvider",
    "codeAction/resolve": "codeActionProvider.resolveProvider",
    "completionItem/resolve": "completionProvider.resolveProvider",
    "inlayHint/resolve": "inlayHintProvider.resolveProvider",
    "textDocument/formatting": "documentFormattingProvider",
    "textDocument/rangeFormatting": "documentRangeFormattingProvider",
    "textDocument/onTypeFormatting": "documentOnTypeFormattingProvider",
    "textDocument/foldingRange": "foldingRangeProvider",
    "textDocument/selectionRange": "selectionRangeProvider",
    "textDocument/documentLink": "documentLinkProvider",
    "documentLink/resolve": "documentLinkProvider.resolveProvider",
    "textDocument/codeLens": "codeLensProvider",
    "textDocument/linkedEditingRange": "linkedEditingRangeProvider",
    "textDocument/inlineValue": "inlineValueProvider",
    "textDocument/moniker": "monikerProvider",
    "textDocument/diagnostic": "diagnosticProvider",
    "textDocument/prepareCallHierarchy": "callHierarchyProvider",
    "callHierarchy/incomingCalls": "callHierarchyProvider",
    "callHierarchy/outgoingCalls": "callHierarchyProvider",
    "textDocument/prepareTypeHierarchy": "typeHierarchyProvider",
    "typeHierarchy/subtypes": "typeHierarchyProvider",
    "typeHierarchy/supertypes": "typeHierarchyProvider",
}


@dataclass
class CheckRecord:
    name: str
    method: str
    status: str
    latency_ms: float = 0.0
    detail: str = ""
    unsure_context: dict[str, Any] | None = None

    def to_dict(self) -> dict[str, Any]:
        d: dict[str, Any] = {
            "name": self.name,
            "method": self.method,
            "status": self.status,
            "latency_ms": round(self.latency_ms, 2),
            "detail": self.detail,
        }
        if self.unsure_context is not None:
            d["unsure_context"] = self.unsure_context
        return d


def _normalize_locations(result: Any) -> list[dict[str, Any]] | None:
    """Normalizes Location | Location[] | LocationLink[] -> [{uri, line, character, end_line, end_char}]."""
    if result is None:
        return []
    raw_list: list[Any]
    if isinstance(result, dict):
        raw_list = [result]
    elif isinstance(result, list):
        raw_list = result
    else:
        return None

    out: list[dict[str, Any]] = []
    for item in raw_list:
        if not isinstance(item, dict):
            return None
        if "uri" in item and isinstance(item.get("range"), dict):
            uri = item["uri"]
            rng = item["range"]
        elif "targetUri" in item and isinstance(
            item.get("targetSelectionRange") or item.get("targetRange"), dict
        ):
            uri = item["targetUri"]
            rng = item.get("targetSelectionRange") or item["targetRange"]
        else:
            return None
        start = rng.get("start")
        end = rng.get("end")
        if not isinstance(start, dict) or not isinstance(end, dict):
            return None
        sl, sc = start.get("line"), start.get("character")
        el, ec = end.get("line"), end.get("character")
        if not all(isinstance(v, int) and v >= 0 for v in (sl, sc, el, ec)):
            return None
        out.append({
            "uri": uri,
            "path": path_for(uri),
            "line": sl + 1,  # 1-based for readable assertions
            "character": sc,
            "end_line": el + 1,
            "end_character": ec,
        })
    return out


def _normalize_completion_items(result: Any) -> list[dict[str, Any]] | None:
    if result is None:
        return []
    if isinstance(result, list):
        items = result
    elif isinstance(result, dict) and isinstance(result.get("items"), list):
        items = result["items"]
    else:
        return None
    for it in items:
        if not isinstance(it, dict) or not isinstance(it.get("label"), str):
            return None
    return items


def _snippet_around(text: str, line_0: int, radius: int = 2) -> str:
    lines = text.splitlines()
    lo = max(0, line_0 - radius)
    hi = min(len(lines), line_0 + radius + 1)
    return "\n".join(f"{i + 1}: {lines[i]}" for i in range(lo, hi))


class SuiteSession:
    """Drives one LSP server over a temporary fixture workspace and records checks."""

    def __init__(
        self,
        client: Client,
        work_dir: str,
        *,
        server_name: str,
        log_path: str | None = None,
        strict_unsure: bool = False,
        default_timeout: float = 30.0,
    ):
        self.client = client
        self.work_dir = os.path.realpath(work_dir)
        self.server_name = server_name
        self.log_path = log_path
        self.strict_unsure = strict_unsure
        self.default_timeout = default_timeout
        self.records: list[CheckRecord] = []
        self.texts: dict[str, str] = {}

    def abs_path(self, rel_path: str) -> str:
        if os.path.isabs(rel_path):
            return os.path.realpath(rel_path)
        return os.path.realpath(os.path.join(self.work_dir, rel_path))

    def rel_path(self, abs_or_uri: str) -> str:
        p = path_for(abs_or_uri)
        real = os.path.realpath(p)
        prefix = self.work_dir + os.sep
        if real.startswith(prefix):
            return real[len(prefix):]
        return os.path.basename(real)

    def open(self, rel_path: str, text: str | None = None) -> str:
        full = self.abs_path(rel_path)
        content = self.client.open(full, text=text)
        self.texts[rel_path] = content
        return content

    def read_text(self, rel_path: str) -> str:
        if rel_path in self.texts:
            return self.texts[rel_path]
        with open(self.abs_path(rel_path), encoding="utf-8") as f:
            content = f.read()
        self.texts[rel_path] = content
        return content

    def set_line(self, rel_path: str, line_0: int, new_line: str) -> str:
        lines = self.read_text(rel_path).splitlines()
        while len(lines) <= line_0:
            lines.append("")
        lines[line_0] = new_line
        updated = "\n".join(lines) + "\n"
        self.client.change(self.abs_path(rel_path), updated)
        self.texts[rel_path] = updated
        return updated

    def insert_line(self, rel_path: str, line_0: int, new_line: str) -> str:
        lines = self.read_text(rel_path).splitlines()
        lines.insert(line_0, new_line)
        updated = "\n".join(lines) + "\n"
        self.client.change(self.abs_path(rel_path), updated)
        self.texts[rel_path] = updated
        return updated

    def write_file(self, rel_path: str, content: str) -> str:
        full = os.path.join(self.work_dir, rel_path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as f:
            f.write(content)
        self.texts[rel_path] = content
        return full

    def pos_of(self, rel_path: str, needle: str, *, line_1: int | None = None, shift: int = 0) -> tuple[int, int]:
        """Returns 0-based (line, col) of *needle* (+ *shift*), optionally on 1-based *line_1*."""
        text = self.read_text(rel_path)
        if line_1 is not None:
            lines = text.splitlines()
            line_str = lines[line_1 - 1]
            col = line_str.index(needle) + shift
            return line_1 - 1, col
        off = text.index(needle) + shift
        before = text[:off]
        return before.count("\n"), off - (before.rfind("\n") + 1)

    def at(self, rel_path: str, line_0: int, col_0: int) -> dict[str, Any]:
        return self.client.at(self.abs_path(rel_path), line_0, col_0)

    def record(
        self,
        name: str,
        method: str,
        status: str,
        detail: str = "",
        latency_ms: float = 0.0,
        unsure_context: dict[str, Any] | None = None,
    ) -> CheckRecord:
        if status == UNSURE and self.strict_unsure:
            status = FAIL
            detail = f"[strict] {detail}"
        rec = CheckRecord(
            name=name,
            method=method,
            status=status,
            latency_ms=latency_ms,
            detail=detail,
            unsure_context=unsure_context,
        )
        self.records.append(rec)
        return rec

    def _call(
        self,
        name: str,
        method: str,
        params: Any,
        *,
        timeout: float | None = None,
        check_capability: bool = True,
    ) -> tuple[bool, Any, float]:
        """Stage 0 wrapper: checks capability, executes RPC, catches errors/timeouts."""
        if check_capability and method in METHOD_CAPABILITY:
            cap = METHOD_CAPABILITY[method]
            if not self.client.supports(cap):
                self.record(name, method, UNSUPPORTED, f"server did not advertise {cap}")
                return False, None, 0.0
        try:
            msg, ms = self.client.request_raw(method, params, timeout=timeout or self.default_timeout)
        except TimeoutError:
            self.record(name, method, ERROR, f"timeout after {timeout or self.default_timeout}s")
            return False, None, (timeout or self.default_timeout) * 1000.0
        except EOFError as exc:
            self.record(name, method, ERROR, f"server crashed/exited: {exc}")
            return False, None, 0.0
        if "error" in msg:
            err = msg["error"]
            self.record(
                name,
                method,
                ERROR,
                f"JSON-RPC error {err.get('code')}: {err.get('message')}",
                latency_ms=ms,
            )
            return False, None, ms
        return True, msg.get("result"), ms

    # --- Stage 1 / Stage 2 feature checks ---

    def check_hover(
        self,
        name: str,
        rel_path: str,
        pos: tuple[int, int],
        *,
        expect_type: str | None = None,
        expect_contains: list[str] | None = None,
        expect_any_contains: list[str] | None = None,
        expect_none: bool = False,
        strict: bool = False,
    ) -> CheckRecord:
        method = "textDocument/hover"
        ok, res, ms = self._call(name, method, self.at(rel_path, pos[0], pos[1]))
        if not ok:
            return self.records[-1]

        text = extract_hover_text(res)
        if expect_none:
            if not text:
                return self.record(name, method, PASS, "no hover as expected", ms)
            return self.record(name, method, FAIL, f"expected no hover, got: {text[:120]!r}", ms)

        if res is not None and text is None:
            return self.record(name, method, PROTOCOL_FAIL, f"invalid Hover payload: {res!r}"[:160], ms)
        if not text or not text.strip():
            return self.record(name, method, FAIL, "empty hover response", ms)

        failures: list[str] = []
        if expect_type:
            matched, why = hover_mentions_type(text, expect_type)
            if not matched:
                failures.append(why)
        if expect_contains:
            for needle in expect_contains:
                if needle not in text:
                    failures.append(f"missing {needle!r}")
        if expect_any_contains:
            if not any(n in text for n in expect_any_contains):
                failures.append(f"none of {expect_any_contains!r} found")

        if not failures:
            preview = text.replace("\n", " | ")[:100]
            return self.record(name, method, PASS, preview, ms)

        # Stage 2: server responded with non-empty hover text that didn't match strict rule.
        status = FAIL if strict else UNSURE
        ctx = None if strict else {
            "file": rel_path,
            "position": {"line": pos[0] + 1, "character": pos[1]},
            "snippet": _snippet_around(self.read_text(rel_path), pos[0]),
            "expected": {
                "type": expect_type,
                "contains": expect_contains,
                "any_contains": expect_any_contains,
            },
            "raw_response": text,
            "reason": "; ".join(failures),
        }
        return self.record(
            name,
            method,
            status,
            f"{'; '.join(failures)} (got: {text.replace(chr(10), ' | ')[:100]})",
            ms,
            unsure_context=ctx,
        )

    def check_definition(
        self,
        name: str,
        rel_path: str,
        pos: tuple[int, int],
        *,
        method: str = "textDocument/definition",
        expect_file: str | None = None,
        expect_line: int | None = None,
        expect_count: int | None = None,
        expect_min_count: int | None = None,
        expect_entries: list[str] | None = None,
    ) -> CheckRecord:
        ok, res, ms = self._call(name, method, self.at(rel_path, pos[0], pos[1]))
        if not ok:
            return self.records[-1]
        locs = _normalize_locations(res)
        if locs is None:
            return self.record(name, method, PROTOCOL_FAIL, f"invalid location response: {res!r}"[:160], ms)

        rendered = sorted(f"{self.rel_path(l['uri'])}:{l['line']}" for l in locs)
        if expect_count is not None and len(locs) != expect_count:
            return self.record(name, method, FAIL, f"expected {expect_count} loc(s), got {len(locs)}: {rendered}", ms)
        if expect_min_count is not None and len(locs) < expect_min_count:
            return self.record(name, method, FAIL, f"expected >= {expect_min_count} loc(s), got {len(locs)}: {rendered}", ms)
        if expect_file is not None:
            matched_file = [
                l for l in locs
                if self.rel_path(l["uri"]).endswith(expect_file) or os.path.basename(l["path"]) == expect_file
            ]
            if not matched_file:
                return self.record(name, method, FAIL, f"expected file {expect_file!r}, got {rendered}", ms)
            if expect_line is not None and not any(l["line"] == expect_line for l in matched_file):
                return self.record(name, method, FAIL, f"expected {expect_file}:{expect_line}, got {rendered}", ms)
        elif expect_line is not None:
            if not any(l["line"] == expect_line for l in locs):
                return self.record(name, method, FAIL, f"expected line {expect_line}, got {rendered}", ms)
        if expect_entries is not None:
            missing = [e for e in expect_entries if not any(r.endswith(e) for r in rendered)]
            if missing:
                return self.record(name, method, FAIL, f"missing {missing}, got {rendered}", ms)
        return self.record(name, method, PASS, ", ".join(rendered) or "(empty)", ms)

    def check_references(
        self,
        name: str,
        rel_path: str,
        pos: tuple[int, int],
        *,
        include_declaration: bool = True,
        expect_entries: list[str] | None = None,
        expect_exact_entries: list[str] | None = None,
        expect_lines: list[int] | None = None,
        expect_count: int | None = None,
        expect_min_count: int | None = None,
    ) -> CheckRecord:
        method = "textDocument/references"
        params = {**self.at(rel_path, pos[0], pos[1]), "context": {"includeDeclaration": include_declaration}}
        ok, res, ms = self._call(name, method, params)
        if not ok:
            return self.records[-1]
        locs = _normalize_locations(res)
        if locs is None:
            return self.record(name, method, PROTOCOL_FAIL, f"invalid references response: {res!r}"[:160], ms)

        rendered = sorted(f"{self.rel_path(l['uri'])}:{l['line']}" for l in locs)
        if expect_count is not None and len(locs) != expect_count:
            return self.record(name, method, FAIL, f"expected {expect_count} refs, got {len(locs)}: {rendered}", ms)
        if expect_min_count is not None and len(locs) < expect_min_count:
            return self.record(name, method, FAIL, f"expected >= {expect_min_count} refs, got {len(locs)}: {rendered}", ms)
        if expect_exact_entries is not None and rendered != sorted(expect_exact_entries):
            return self.record(name, method, FAIL, f"expected {sorted(expect_exact_entries)}, got {rendered}", ms)
        if expect_entries is not None:
            missing = [e for e in expect_entries if e not in rendered]
            if missing:
                return self.record(name, method, FAIL, f"missing {missing}, got {rendered}", ms)
        if expect_lines is not None:
            got_lines = sorted(l["line"] for l in locs)
            missing_lines = [ln for ln in expect_lines if ln not in got_lines]
            if missing_lines:
                return self.record(name, method, FAIL, f"missing lines {missing_lines}, got {got_lines}", ms)
        return self.record(name, method, PASS, ", ".join(rendered), ms)

    def check_highlights(
        self,
        name: str,
        rel_path: str,
        pos: tuple[int, int],
        *,
        expect_lines: list[int] | None = None,
        expect_min_count: int | None = None,
    ) -> CheckRecord:
        method = "textDocument/documentHighlight"
        ok, res, ms = self._call(name, method, self.at(rel_path, pos[0], pos[1]))
        if not ok:
            return self.records[-1]
        if res is None:
            res = []
        if not isinstance(res, list):
            return self.record(name, method, PROTOCOL_FAIL, f"expected list, got {type(res).__name__}", ms)
        got_lines = sorted(item["range"]["start"]["line"] + 1 for item in res if isinstance(item, dict) and "range" in item)
        if expect_min_count is not None and len(got_lines) < expect_min_count:
            return self.record(name, method, FAIL, f"expected >= {expect_min_count} highlights, got {got_lines}", ms)
        if expect_lines is not None:
            missing = [ln for ln in expect_lines if ln not in got_lines]
            if missing:
                return self.record(name, method, FAIL, f"missing lines {missing}, got {got_lines}", ms)
        return self.record(name, method, PASS, f"lines {got_lines}", ms)

    def check_completion(
        self,
        name: str,
        rel_path: str,
        pos: tuple[int, int],
        *,
        expect_includes: list[str] | None = None,
        expect_excludes: list[str] | None = None,
        expect_top_k: tuple[list[str], int] | None = None,
        expect_min_count: int | None = None,
        expect_detail_for: tuple[str, str] | None = None,
    ) -> CheckRecord:
        method = "textDocument/completion"
        ok, res, ms = self._call(name, method, self.at(rel_path, pos[0], pos[1]))
        if not ok:
            return self.records[-1]
        items = _normalize_completion_items(res)
        if items is None:
            return self.record(name, method, PROTOCOL_FAIL, f"invalid completion payload: {res!r}"[:160], ms)

        raw_labels = [it["label"] for it in items]
        norm_labels = [normalize_completion_label(l) for l in raw_labels]
        all_labels = set(raw_labels) | set(norm_labels)

        if expect_min_count is not None and len(items) < expect_min_count:
            return self.record(name, method, FAIL, f"expected >= {expect_min_count} items, got {len(items)}", ms)
        if expect_includes:
            missing = [
                lbl for lbl in expect_includes
                if lbl not in all_labels and normalize_completion_label(lbl) not in all_labels
            ]
            if missing:
                return self.record(name, method, FAIL, f"missing {missing}; top={raw_labels[:10]}", ms)
        if expect_excludes:
            unwanted = [lbl for lbl in expect_excludes if lbl in raw_labels]
            if unwanted:
                return self.record(name, method, FAIL, f"unexpected {unwanted} in completion", ms)
        if expect_top_k is not None:
            want_labels, k = expect_top_k
            top_raw = raw_labels[:k]
            top_norm = norm_labels[:k]
            top_set = set(top_raw) | set(top_norm)
            missing = [
                lbl for lbl in want_labels
                if lbl not in top_set and normalize_completion_label(lbl) not in top_set
            ]
            if missing:
                return self.record(name, method, FAIL, f"expected {want_labels} in top {k}, got {top_raw}", ms)
        if expect_detail_for is not None:
            target_lbl, sub = expect_detail_for
            matched_items = [
                it for it in items
                if it["label"] == target_lbl or normalize_completion_label(it["label"]) == target_lbl
            ]
            if not matched_items:
                return self.record(name, method, FAIL, f"item {target_lbl!r} not found", ms)
            details = [it.get("detail") or "" for it in matched_items]
            if not any(sub in d for d in details):
                return self.record(
                    name,
                    method,
                    UNSURE,
                    f"item {target_lbl!r} detail missing {sub!r} (got {details[:3]})",
                    ms,
                    unsure_context={
                        "file": rel_path,
                        "position": {"line": pos[0] + 1, "character": pos[1]},
                        "expected": {"label": target_lbl, "detail_contains": sub},
                        "raw_response": matched_items[:3],
                        "reason": f"detail missing {sub!r}",
                    },
                )
        return self.record(name, method, PASS, f"n={len(items)} top={raw_labels[:6]}", ms)

    def check_signature_help(
        self,
        name: str,
        rel_path: str,
        pos: tuple[int, int],
        *,
        expect_contains: list[str] | None = None,
        expect_active_param: int | None = None,
        expect_min_sigs: int = 1,
    ) -> CheckRecord:
        method = "textDocument/signatureHelp"
        ok, res, ms = self._call(name, method, self.at(rel_path, pos[0], pos[1]))
        if not ok:
            return self.records[-1]
        if not isinstance(res, dict) or not isinstance(res.get("signatures"), list):
            return self.record(name, method, FAIL, f"empty or invalid signatureHelp: {res!r}"[:120], ms)
        sigs = res["signatures"]
        if len(sigs) < expect_min_sigs:
            return self.record(name, method, FAIL, f"expected >= {expect_min_sigs} signatures, got {len(sigs)}", ms)
        labels = [s.get("label", "") for s in sigs if isinstance(s, dict)]
        joined = " | ".join(labels)
        if expect_active_param is not None:
            active_sig_idx = res.get("activeSignature", 0) or 0
            sig_obj = sigs[active_sig_idx] if active_sig_idx < len(sigs) else sigs[0]
            got_param = sig_obj.get("activeParameter", res.get("activeParameter"))
            if got_param != expect_active_param:
                return self.record(
                    name,
                    method,
                    FAIL,
                    f"expected activeParameter={expect_active_param}, got {got_param} ({joined[:80]})",
                    ms,
                )
        if expect_contains:
            missing = [c for c in expect_contains if c not in joined]
            if missing:
                return self.record(
                    name,
                    method,
                    UNSURE,
                    f"signatures missing {missing} (got: {joined[:100]})",
                    ms,
                    unsure_context={
                        "file": rel_path,
                        "position": {"line": pos[0] + 1, "character": pos[1]},
                        "expected": {"contains": expect_contains},
                        "raw_response": labels,
                        "reason": f"missing {missing}",
                    },
                )
        return self.record(name, method, PASS, f"{len(sigs)} sig(s): {joined[:90]}", ms)

    def check_inlay_hints(
        self,
        name: str,
        rel_path: str,
        start_line: int,
        end_line: int,
        *,
        expect_contains: list[str] | None = None,
        expect_min_count: int | None = None,
        strict: bool = False,
    ) -> CheckRecord:
        method = "textDocument/inlayHint"
        params = {
            "textDocument": {"uri": uri_for(self.abs_path(rel_path))},
            "range": {
                "start": {"line": start_line, "character": 0},
                "end": {"line": end_line, "character": 0},
            },
        }
        ok, res, ms = self._call(name, method, params)
        if not ok:
            return self.records[-1]
        if res is None:
            res = []
        if not isinstance(res, list):
            return self.record(name, method, PROTOCOL_FAIL, f"expected list, got {type(res).__name__}", ms)
        rendered: list[str] = []
        for h in res:
            if not isinstance(h, dict):
                continue
            lbl = h.get("label", "")
            if isinstance(lbl, list):
                lbl = "".join(p.get("value", "") for p in lbl if isinstance(p, dict))
            ln = (h.get("position") or {}).get("line", -1) + 1
            col = (h.get("position") or {}).get("character", -1)
            rendered.append(f"{ln}:{col}{lbl}")
        joined = "  ".join(rendered)
        if expect_min_count is not None and len(rendered) < expect_min_count:
            return self.record(name, method, FAIL, f"expected >= {expect_min_count} hints, got {len(rendered)}: {joined}", ms)
        if expect_contains:
            missing = [c for c in expect_contains if c not in joined]
            if missing:
                status = FAIL if strict else UNSURE
                ctx = None if strict else {
                    "file": rel_path,
                    "expected": {"contains": expect_contains},
                    "raw_response": rendered,
                    "reason": f"missing {missing}",
                }
                return self.record(name, method, status, f"missing {missing}; got: {joined[:120]}", ms, unsure_context=ctx)
        return self.record(name, method, PASS, joined[:120] or "(0 hints)", ms)

    def check_document_symbols(
        self,
        name: str,
        rel_path: str,
        *,
        expect_names: list[str] | None = None,
        expect_children: dict[str, list[str]] | None = None,
    ) -> CheckRecord:
        method = "textDocument/documentSymbol"
        ok, res, ms = self._call(name, method, {"textDocument": {"uri": uri_for(self.abs_path(rel_path))}})
        if not ok:
            return self.records[-1]
        if not isinstance(res, list):
            return self.record(name, method, PROTOCOL_FAIL, f"expected list, got {type(res).__name__}", ms)
        flat_names: list[str] = []
        children_map: dict[str, list[str]] = {}

        def walk(nodes: list[dict[str, Any]]) -> None:
            for n in nodes:
                if not isinstance(n, dict) or not isinstance(n.get("name"), str):
                    continue
                flat_names.append(n["name"])
                kids = n.get("children") or []
                if isinstance(kids, list):
                    children_map.setdefault(n["name"], []).extend(
                        k["name"] for k in kids if isinstance(k, dict) and isinstance(k.get("name"), str)
                    )
                    walk(kids)

        walk(res)
        if expect_names:
            def _sym_matches(got: str, want: str) -> bool:
                return got == want or got == f"self.{want}" or got.endswith(f".{want}") or got.endswith(f"::{want}")

            missing = [nm for nm in expect_names if not any(_sym_matches(g, nm) for g in flat_names)]
            if missing:
                return self.record(name, method, FAIL, f"missing symbols {missing}; got {flat_names[:15]}", ms)
        if expect_children:
            for parent, want_kids in expect_children.items():
                got_kids = children_map.get(parent, [])
                missing = [k for k in want_kids if k not in got_kids]
                if missing:
                    return self.record(name, method, FAIL, f"{parent} missing children {missing}; got {got_kids}", ms)
        return self.record(name, method, PASS, f"{len(flat_names)} symbols", ms)

    def check_semantic_tokens(
        self,
        name: str,
        rel_path: str,
        *,
        expect_min_tokens: int = 1,
    ) -> CheckRecord:
        method = "textDocument/semanticTokens/full"
        ok, res, ms = self._call(name, method, {"textDocument": {"uri": uri_for(self.abs_path(rel_path))}})
        if not ok:
            return self.records[-1]
        if not isinstance(res, dict) or not isinstance(res.get("data"), list):
            return self.record(name, method, PROTOCOL_FAIL, f"invalid semanticTokens payload: {res!r}"[:120], ms)
        data = res["data"]
        if len(data) % 5 != 0:
            return self.record(name, method, PROTOCOL_FAIL, f"token data len {len(data)} not divisible by 5", ms)
        count = len(data) // 5
        if count < expect_min_tokens:
            return self.record(name, method, FAIL, f"expected >= {expect_min_tokens} tokens, got {count}", ms)
        return self.record(name, method, PASS, f"{count} tokens", ms)

    def check_prepare_rename(
        self,
        name: str,
        rel_path: str,
        pos: tuple[int, int],
        *,
        expect_allowed: bool = True,
        expect_placeholder: str | None = None,
    ) -> CheckRecord:
        method = "textDocument/prepareRename"
        # Some servers advertise renameProvider: true (without prepareProvider: true).
        if not self.client.supports("renameProvider"):
            return self.record(name, method, UNSUPPORTED, "server did not advertise renameProvider")
        try:
            msg, ms = self.client.request_raw(method, self.at(rel_path, pos[0], pos[1]), timeout=self.default_timeout)
        except (TimeoutError, EOFError) as exc:
            return self.record(name, method, ERROR, str(exc))

        if not expect_allowed:
            if "error" in msg or msg.get("result") is None:
                return self.record(name, method, PASS, "refused as expected", ms)
            return self.record(name, method, FAIL, f"expected refusal, got {msg.get('result')!r}", ms)

        if "error" in msg:
            return self.record(name, method, FAIL, f"prepareRename error: {msg['error']}", ms)
        res = msg.get("result")
        if not isinstance(res, dict):
            return self.record(name, method, FAIL, f"expected range/placeholder, got {res!r}", ms)
        ph = res.get("placeholder")
        if expect_placeholder is not None and ph is not None and ph != expect_placeholder:
            return self.record(name, method, FAIL, f"expected placeholder {expect_placeholder!r}, got {ph!r}", ms)
        return self.record(name, method, PASS, f"placeholder={ph!r}", ms)

    def check_rename(
        self,
        name: str,
        rel_path: str,
        pos: tuple[int, int],
        new_name: str,
        *,
        expect_files: dict[str, int] | None = None,
        expect_min_edits: int | None = None,
        expect_edit_count: int | None = None,
        expect_applied_contains: dict[str, list[str]] | None = None,
    ) -> CheckRecord:
        method = "textDocument/rename"
        params = {**self.at(rel_path, pos[0], pos[1]), "newName": new_name}
        ok, res, ms = self._call(name, method, params)
        if not ok:
            return self.records[-1]
        if not isinstance(res, dict):
            return self.record(name, method, FAIL, f"expected WorkspaceEdit, got {res!r}", ms)
        by_uri = extract_workspace_edits(res)
        counts = {self.rel_path(u): len(es) for u, es in by_uri.items()}
        total = sum(counts.values())
        if expect_edit_count is not None and total != expect_edit_count:
            return self.record(name, method, FAIL, f"expected {expect_edit_count} edits, got {total} ({counts})", ms)
        if expect_min_edits is not None and total < expect_min_edits:
            return self.record(name, method, FAIL, f"expected >= {expect_min_edits} edits, got {total} ({counts})", ms)
        if expect_files is not None and counts != expect_files:
            return self.record(name, method, FAIL, f"expected files {expect_files}, got {counts}", ms)
        if expect_applied_contains:
            for target_rel, needles in expect_applied_contains.items():
                target_uri = uri_for(self.abs_path(target_rel))
                edits = by_uri.get(target_uri, [])
                applied = apply_text_edits(self.read_text(target_rel), edits)
                missing = [n for n in needles if n not in applied]
                if missing:
                    return self.record(name, method, FAIL, f"applied edit to {target_rel} missing {missing}", ms)
        return self.record(name, method, PASS, f"{total} edits across {counts}", ms)

    def check_call_hierarchy(
        self,
        name: str,
        rel_path: str,
        pos: tuple[int, int],
        direction: str,
        *,
        expect_names: list[str] | None = None,
        expect_min_count: int = 1,
    ) -> CheckRecord:
        prep_method = "textDocument/prepareCallHierarchy"
        ok, items, ms1 = self._call(name, prep_method, self.at(rel_path, pos[0], pos[1]))
        if not ok:
            return self.records[-1]
        if not isinstance(items, list) or not items:
            return self.record(name, prep_method, FAIL, f"prepareCallHierarchy returned {items!r}", ms1)
        self.record(f"{name} (prepare)", prep_method, PASS, f"{len(items)} item(s)", ms1)
        follow = "callHierarchy/incomingCalls" if direction == "incoming" else "callHierarchy/outgoingCalls"
        ok2, calls, ms2 = self._call(name, follow, {"item": items[0]}, check_capability=False)
        if not ok2:
            return self.records[-1]
        if not isinstance(calls, list):
            return self.record(name, follow, PROTOCOL_FAIL, f"expected list, got {type(calls).__name__}", ms1 + ms2)
        key = "from" if direction == "incoming" else "to"
        names = [
            f"{c[key].get('name', '')} {c[key].get('detail', '')}".strip()
            for c in calls
            if isinstance(c, dict) and isinstance(c.get(key), dict)
        ]
        if len(calls) < expect_min_count:
            return self.record(name, follow, FAIL, f"expected >= {expect_min_count} calls, got {len(calls)}", ms1 + ms2)
        if expect_names:
            joined = " | ".join(names)
            missing = [nm for nm in expect_names if nm not in joined]
            if missing:
                return self.record(name, follow, FAIL, f"missing {missing}; got {names[:8]}", ms1 + ms2)
        return self.record(name, follow, PASS, f"{len(calls)} call(s): {names[:5]}", ms1 + ms2)

    def check_type_hierarchy(
        self,
        name: str,
        rel_path: str,
        pos: tuple[int, int],
        direction: str,
        *,
        expect_names: list[str] | None = None,
    ) -> CheckRecord:
        prep_method = "textDocument/prepareTypeHierarchy"
        ok, items, ms1 = self._call(name, prep_method, self.at(rel_path, pos[0], pos[1]))
        if not ok:
            return self.records[-1]
        if not isinstance(items, list) or not items:
            return self.record(name, prep_method, FAIL, f"prepareTypeHierarchy returned {items!r}", ms1)
        self.record(f"{name} (prepare)", prep_method, PASS, f"{len(items)} item(s)", ms1)
        follow = "typeHierarchy/subtypes" if direction == "subtypes" else "typeHierarchy/supertypes"
        ok2, res, ms2 = self._call(name, follow, {"item": items[0]}, check_capability=False)
        if not ok2:
            return self.records[-1]
        if not isinstance(res, list):
            return self.record(name, follow, PROTOCOL_FAIL, f"expected list, got {type(res).__name__}", ms1 + ms2)
        names = sorted(it.get("name", "") for it in res if isinstance(it, dict))
        if expect_names:
            missing = [nm for nm in expect_names if not any(g == nm or g.endswith(f"::{nm}") for g in names)]
            if missing:
                return self.record(name, follow, FAIL, f"missing {missing}; got {names}", ms1 + ms2)
        return self.record(name, follow, PASS, f"{names}", ms1 + ms2)

    def check_code_actions(
        self,
        name: str,
        rel_path: str,
        start_pos: tuple[int, int],
        end_pos: tuple[int, int],
        *,
        diagnostics: list[dict[str, Any]] | None = None,
        only: list[str] | None = None,
        expect_title_contains: list[str] | None = None,
    ) -> CheckRecord:
        method = "textDocument/codeAction"
        context: dict[str, Any] = {"diagnostics": diagnostics or []}
        if only:
            context["only"] = only
        params = {
            "textDocument": {"uri": uri_for(self.abs_path(rel_path))},
            "range": {
                "start": {"line": start_pos[0], "character": start_pos[1]},
                "end": {"line": end_pos[0], "character": end_pos[1]},
            },
            "context": context,
        }
        ok, res, ms = self._call(name, method, params)
        if not ok:
            return self.records[-1]
        if res is None:
            res = []
        if not isinstance(res, list):
            return self.record(name, method, PROTOCOL_FAIL, f"expected list, got {type(res).__name__}", ms)
        titles = [a.get("title", "") for a in res if isinstance(a, dict)]
        if expect_title_contains:
            joined = " | ".join(titles)
            missing = [t for t in expect_title_contains if t not in joined]
            if missing:
                return self.record(name, method, FAIL, f"missing {missing}; got {titles}", ms)
        return self.record(name, method, PASS, " | ".join(titles) or "(none)", ms)

    def check_workspace_symbol(
        self,
        name: str,
        query: str,
        *,
        expect_names: list[str] | None = None,
        expect_min_count: int = 1,
    ) -> CheckRecord:
        method = "workspace/symbol"
        ok, res, ms = self._call(name, method, {"query": query})
        if not ok:
            return self.records[-1]
        if res is None:
            res = []
        if not isinstance(res, list):
            return self.record(name, method, PROTOCOL_FAIL, f"expected list, got {type(res).__name__}", ms)
        names = [s.get("name", "") for s in res if isinstance(s, dict)]
        if len(names) < expect_min_count:
            return self.record(name, method, FAIL, f"expected >= {expect_min_count} symbols, got {len(names)}", ms)
        if expect_names:
            missing = [n for n in expect_names if not any(n == got or got.endswith(f"::{n}") for got in names)]
            if missing:
                return self.record(name, method, FAIL, f"missing {missing}; got {names[:12]}", ms)
        return self.record(name, method, PASS, f"{len(names)} symbols: {names[:6]}", ms)

    def check_semantic_tokens_range(
        self,
        name: str,
        rel_path: str,
        start_line: int,
        end_line: int,
        *,
        expect_min_tokens: int = 1,
    ) -> CheckRecord:
        method = "textDocument/semanticTokens/range"
        params = {
            "textDocument": {"uri": uri_for(self.abs_path(rel_path))},
            "range": {
                "start": {"line": start_line, "character": 0},
                "end": {"line": end_line, "character": 0},
            },
        }
        ok, res, ms = self._call(name, method, params)
        if not ok:
            return self.records[-1]
        if not isinstance(res, dict) or not isinstance(res.get("data"), list):
            return self.record(name, method, PROTOCOL_FAIL, f"invalid semanticTokens/range payload: {res!r}"[:120], ms)
        data = res["data"]
        if len(data) % 5 != 0:
            return self.record(name, method, PROTOCOL_FAIL, f"token data len {len(data)} not divisible by 5", ms)
        count = len(data) // 5
        if count < expect_min_tokens:
            return self.record(name, method, FAIL, f"expected >= {expect_min_tokens} tokens, got {count}", ms)
        return self.record(name, method, PASS, f"{count} range tokens", ms)

    def check_folding_range(
        self,
        name: str,
        rel_path: str,
        *,
        expect_min_count: int = 1,
    ) -> CheckRecord:
        method = "textDocument/foldingRange"
        ok, res, ms = self._call(name, method, {"textDocument": {"uri": uri_for(self.abs_path(rel_path))}})
        if not ok:
            return self.records[-1]
        if res is None:
            res = []
        if not isinstance(res, list):
            return self.record(name, method, PROTOCOL_FAIL, f"expected list, got {type(res).__name__}", ms)
        for item in res:
            if not isinstance(item, dict):
                return self.record(name, method, PROTOCOL_FAIL, f"invalid FoldingRange: {item!r}", ms)
            sl, el = item.get("startLine"), item.get("endLine")
            if not (isinstance(sl, int) and isinstance(el, int) and 0 <= sl <= el):
                return self.record(name, method, PROTOCOL_FAIL, f"bad FoldingRange bounds: {item!r}", ms)
        if len(res) < expect_min_count:
            return self.record(name, method, FAIL, f"expected >= {expect_min_count} folds, got {len(res)}", ms)
        return self.record(name, method, PASS, f"{len(res)} folding ranges", ms)

    def check_selection_range(
        self,
        name: str,
        rel_path: str,
        positions: list[tuple[int, int]],
        *,
        expect_min_depth: int = 2,
    ) -> CheckRecord:
        method = "textDocument/selectionRange"
        params = {
            "textDocument": {"uri": uri_for(self.abs_path(rel_path))},
            "positions": [{"line": l, "character": c} for l, c in positions],
        }
        ok, res, ms = self._call(name, method, params)
        if not ok:
            return self.records[-1]
        if not isinstance(res, list) or len(res) != len(positions):
            return self.record(name, method, PROTOCOL_FAIL, f"expected {len(positions)} selection ranges, got {res!r}"[:120], ms)
        depths: list[int] = []
        for sr in res:
            cur = sr
            d = 0
            while isinstance(cur, dict) and isinstance(cur.get("range"), dict):
                d += 1
                cur = cur.get("parent")
            depths.append(d)
        if min(depths) < expect_min_depth:
            return self.record(name, method, FAIL, f"expected depth >= {expect_min_depth}, got {depths}", ms)
        return self.record(name, method, PASS, f"depths={depths}", ms)

    def check_document_links(
        self,
        name: str,
        rel_path: str,
        *,
        expect_targets: list[str] | None = None,
        expect_min_count: int = 1,
    ) -> CheckRecord:
        method = "textDocument/documentLink"
        ok, res, ms = self._call(name, method, {"textDocument": {"uri": uri_for(self.abs_path(rel_path))}})
        if not ok:
            return self.records[-1]
        if res is None:
            res = []
        if not isinstance(res, list):
            return self.record(name, method, PROTOCOL_FAIL, f"expected list, got {type(res).__name__}", ms)
        targets: list[str] = []
        for item in res:
            if not isinstance(item, dict) or not isinstance(item.get("range"), dict):
                return self.record(name, method, PROTOCOL_FAIL, f"invalid DocumentLink: {item!r}", ms)
            if isinstance(item.get("target"), str):
                targets.append(self.rel_path(item["target"]))
        if len(res) < expect_min_count:
            return self.record(name, method, FAIL, f"expected >= {expect_min_count} links, got {len(res)}", ms)
        if expect_targets:
            missing = [t for t in expect_targets if not any(got.endswith(t) for got in targets)]
            if missing:
                return self.record(name, method, FAIL, f"missing link targets {missing}; got {targets}", ms)
        return self.record(name, method, PASS, f"{len(res)} link(s): {targets[:5]}", ms)

    def check_formatting(
        self,
        name: str,
        rel_path: str,
        *,
        expect_contains: list[str] | None = None,
        expect_min_edits: int = 1,
    ) -> CheckRecord:
        method = "textDocument/formatting"
        params = {
            "textDocument": {"uri": uri_for(self.abs_path(rel_path))},
            "options": {"tabSize": 2, "insertSpaces": True},
        }
        ok, res, ms = self._call(name, method, params)
        if not ok:
            return self.records[-1]
        if res is None:
            res = []
        if not isinstance(res, list):
            return self.record(name, method, PROTOCOL_FAIL, f"expected TextEdit[], got {type(res).__name__}", ms)
        if len(res) < expect_min_edits:
            return self.record(name, method, FAIL, f"expected >= {expect_min_edits} edits, got {len(res)}", ms)
        applied = apply_text_edits(self.read_text(rel_path), res)
        if expect_contains:
            missing = [s for s in expect_contains if s not in applied]
            if missing:
                return self.record(name, method, FAIL, f"formatted text missing {missing}", ms)
        return self.record(name, method, PASS, f"{len(res)} edit(s) applied cleanly", ms)

    def check_range_formatting(
        self,
        name: str,
        rel_path: str,
        start_line: int,
        end_line: int,
        *,
        expect_line_eq: dict[int, str] | None = None,
        expect_min_edits: int = 1,
    ) -> CheckRecord:
        method = "textDocument/rangeFormatting"
        params = {
            "textDocument": {"uri": uri_for(self.abs_path(rel_path))},
            "range": {
                "start": {"line": start_line, "character": 0},
                "end": {"line": end_line, "character": 0},
            },
            "options": {"tabSize": 2, "insertSpaces": True},
        }
        ok, res, ms = self._call(name, method, params)
        if not ok:
            return self.records[-1]
        if res is None:
            res = []
        if not isinstance(res, list):
            return self.record(name, method, PROTOCOL_FAIL, f"expected TextEdit[], got {type(res).__name__}", ms)
        if len(res) < expect_min_edits:
            return self.record(name, method, FAIL, f"expected >= {expect_min_edits} edits, got {len(res)}", ms)
        applied_lines = apply_text_edits(self.read_text(rel_path), res).splitlines()
        if expect_line_eq:
            for line_1, expected in expect_line_eq.items():
                got = applied_lines[line_1 - 1] if 0 <= line_1 - 1 < len(applied_lines) else "<EOF>"
                if got != expected:
                    return self.record(name, method, FAIL, f"line {line_1}: expected {expected!r}, got {got!r}", ms)
        return self.record(name, method, PASS, f"{len(res)} range edit(s)", ms)

    def check_optional_method(
        self,
        name: str,
        method: str,
        params: Any,
    ) -> CheckRecord:
        """Probes an optional LSP 3.17 method: UNSUPPORTED if unadvertised, PASS if answered without error."""
        ok, res, ms = self._call(name, method, params)
        if not ok:
            return self.records[-1]
        return self.record(name, method, PASS, f"supported (result type={type(res).__name__})", ms)
