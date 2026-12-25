"""Declarative TOML scenario loader and runner (uses Python 3.11+ stdlib tomllib)."""
from pathlib import Path
import tomllib
from typing import Any

from lsp_suite.annotated import run_annotated_file
from lsp_suite.assertions import SuiteSession
from lsp_suite.runner import SuiteSpec, register_suite


def _resolve_pos(session: SuiteSession, step: dict[str, Any]) -> tuple[int, int]:
    rel = step["file"]
    if "needle" in step:
        return session.pos_of(
            rel,
            step["needle"],
            line_1=step.get("line"),
            shift=int(step.get("shift", 0)),
        )
    return int(step["line"]) - 1, int(step["col"])


def execute_scenario_steps(session: SuiteSession, steps: list[dict[str, Any]]) -> None:
    for idx, step in enumerate(steps):
        action = step["action"]
        name = step.get("name", f"step[{idx}]:{action}")
        rel = step.get("file", "")

        if action == "open":
            session.open(rel)
        elif action == "annotated":
            run_annotated_file(session, rel)
        elif action == "edit_line":
            session.set_line(rel, int(step["line"]) - 1, step["text"])
        elif action == "insert_line":
            session.insert_line(rel, int(step["line"]) - 1, step["text"])
        elif action == "write_file":
            session.write_file(rel, step["content"])
        elif action == "save":
            session.client.save(session.abs_path(rel), text=session.read_text(rel))
        elif action == "close":
            session.client.close_doc(session.abs_path(rel))
        elif action == "hover":
            session.check_hover(
                name,
                rel,
                _resolve_pos(session, step),
                expect_type=step.get("expect_type"),
                expect_contains=step.get("expect_contains"),
                expect_any_contains=step.get("expect_any_contains"),
                expect_none=bool(step.get("expect_none", False)),
            )
        elif action in ("definition", "declaration", "type_definition", "implementation"):
            method_map = {
                "definition": "textDocument/definition",
                "declaration": "textDocument/declaration",
                "type_definition": "textDocument/typeDefinition",
                "implementation": "textDocument/implementation",
            }
            session.check_definition(
                name,
                rel,
                _resolve_pos(session, step),
                method=method_map[action],
                expect_file=step.get("expect_file"),
                expect_line=step.get("expect_line"),
                expect_count=step.get("expect_count"),
                expect_min_count=step.get("expect_min_count"),
                expect_entries=step.get("expect_entries"),
            )
        elif action == "references":
            session.check_references(
                name,
                rel,
                _resolve_pos(session, step),
                include_declaration=bool(step.get("include_declaration", True)),
                expect_entries=step.get("expect_entries"),
                expect_exact_entries=step.get("expect_exact_entries"),
                expect_lines=step.get("expect_lines"),
                expect_count=step.get("expect_count"),
                expect_min_count=step.get("expect_min_count"),
            )
        elif action == "highlights":
            session.check_highlights(
                name,
                rel,
                _resolve_pos(session, step),
                expect_lines=step.get("expect_lines"),
                expect_min_count=step.get("expect_min_count"),
            )
        elif action == "completion":
            top_k = None
            if "expect_top" in step:
                top_k = (list(step["expect_top"]), int(step.get("k", 5)))
            session.check_completion(
                name,
                rel,
                _resolve_pos(session, step),
                expect_includes=step.get("expect_includes"),
                expect_excludes=step.get("expect_excludes"),
                expect_top_k=top_k,
                expect_min_count=step.get("expect_min_count"),
            )
        elif action == "signature_help":
            session.check_signature_help(
                name,
                rel,
                _resolve_pos(session, step),
                expect_contains=step.get("expect_contains"),
                expect_active_param=step.get("expect_active_param"),
                expect_min_sigs=int(step.get("expect_min_sigs", 1)),
            )
        elif action == "inlay_hints":
            session.check_inlay_hints(
                name,
                rel,
                int(step.get("start_line", 1)) - 1,
                int(step.get("end_line", 100)),
                expect_contains=step.get("expect_contains"),
                expect_min_count=step.get("expect_min_count"),
            )
        elif action == "document_symbols":
            session.check_document_symbols(
                name,
                rel,
                expect_names=step.get("expect_names"),
                expect_children=step.get("expect_children"),
            )
        elif action == "workspace_symbol":
            session.check_workspace_symbol(
                name,
                step["query"],
                expect_names=step.get("expect_names"),
                expect_min_count=int(step.get("expect_min_count", 1)),
            )
        elif action == "semantic_tokens":
            session.check_semantic_tokens(name, rel, expect_min_tokens=int(step.get("expect_min_tokens", 1)))
        elif action == "semantic_tokens_range":
            session.check_semantic_tokens_range(
                name,
                rel,
                int(step["start_line"]) - 1,
                int(step["end_line"]),
                expect_min_tokens=int(step.get("expect_min_tokens", 1)),
            )
        elif action == "folding_range":
            session.check_folding_range(name, rel, expect_min_count=int(step.get("expect_min_count", 1)))
        elif action == "selection_range":
            positions = [(int(p["line"]) - 1, int(p["col"])) for p in step["positions"]]
            session.check_selection_range(name, rel, positions, expect_min_depth=int(step.get("expect_min_depth", 2)))
        elif action == "document_links":
            session.check_document_links(
                name,
                rel,
                expect_targets=step.get("expect_targets"),
                expect_min_count=int(step.get("expect_min_count", 1)),
            )
        elif action == "formatting":
            session.check_formatting(
                name,
                rel,
                expect_contains=step.get("expect_contains"),
                expect_min_edits=int(step.get("expect_min_edits", 1)),
            )
        elif action == "range_formatting":
            line_eq = {int(k): v for k, v in step.get("expect_line_eq", {}).items()} or None
            session.check_range_formatting(
                name,
                rel,
                int(step["start_line"]) - 1,
                int(step["end_line"]),
                expect_line_eq=line_eq,
                expect_min_edits=int(step.get("expect_min_edits", 1)),
            )
        elif action == "prepare_rename":
            session.check_prepare_rename(
                name,
                rel,
                _resolve_pos(session, step),
                expect_allowed=bool(step.get("expect_allowed", True)),
                expect_placeholder=step.get("expect_placeholder"),
            )
        elif action == "rename":
            session.check_rename(
                name,
                rel,
                _resolve_pos(session, step),
                step["new_name"],
                expect_files=step.get("expect_files"),
                expect_min_edits=step.get("expect_min_edits"),
                expect_edit_count=step.get("expect_edit_count"),
                expect_applied_contains=step.get("expect_applied_contains"),
            )
        elif action == "code_actions":
            start = (int(step["start_line"]) - 1, int(step.get("start_col", 0)))
            end = (int(step.get("end_line", step["start_line"])) - 1, int(step.get("end_col", 0)))
            session.check_code_actions(
                name,
                rel,
                start,
                end,
                diagnostics=step.get("diagnostics"),
                only=step.get("only"),
                expect_title_contains=step.get("expect_title_contains"),
            )
        elif action == "call_hierarchy":
            session.check_call_hierarchy(
                name,
                rel,
                _resolve_pos(session, step),
                step["direction"],
                expect_names=step.get("expect_names"),
                expect_min_count=int(step.get("expect_min_count", 1)),
            )
        elif action == "type_hierarchy":
            session.check_type_hierarchy(
                name,
                rel,
                _resolve_pos(session, step),
                step["direction"],
                expect_names=step.get("expect_names"),
            )
        else:
            raise ValueError(f"Unknown scenario action: {action!r}")


def load_toml_suite(path: Path) -> SuiteSpec:
    with path.open("rb") as f:
        data = tomllib.load(f)
    steps = list(data.get("steps", []))

    def _run(session: SuiteSession) -> None:
        execute_scenario_steps(session, steps)

    return SuiteSpec(
        name=data["name"],
        fixture=data["fixture"],
        fn=_run,
        entry_file=data.get("entry_file", "src/app.cr"),
        tags=tuple(data.get("tags", ["portable"])),
        server_only=tuple(data.get("server_only", [])),
        init_options_override=dict(data.get("init_options", {})),
    )


def register_toml_dir(directory: Path) -> list[SuiteSpec]:
    specs: list[SuiteSpec] = []
    if not directory.is_dir():
        return specs
    for path in sorted(directory.glob("*.toml")):
        spec = load_toml_suite(path)
        register_suite(spec)
        specs.append(spec)
    return specs
