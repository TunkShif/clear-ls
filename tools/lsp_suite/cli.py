"""CLI entry point for tools/lsp_suite."""
import argparse
import json
import os
import sys

TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if TOOLS_DIR not in sys.path:
    sys.path.insert(0, TOOLS_DIR)

from lsp_suite.audit import format_audit_report, run_corpus_audit  # noqa: E402
from lsp_suite.profiles import list_profiles, load_profile  # noqa: E402
from lsp_suite.report import (  # noqa: E402
    compare_reports,
    format_markdown_table,
    format_method_matrix,
    format_terminal_report,
)
from lsp_suite.review import (  # noqa: E402
    export_unsure_jsonl,
    format_adjudicated_report,
    import_verdicts_jsonl,
    load_cache,
    run_review_cmd,
    suggest_normalizer_rules,
)
from lsp_suite.runner import all_suites, run_all  # noqa: E402


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        prog="lsp_suite",
        description="Crystal LSP feature & semantic testing suite (multi-server).",
    )
    ap.add_argument(
        "--server",
        default="clear-ls",
        help="Comma-separated server profiles or JSON paths (default: clear-ls). "
        f"Built-in: {', '.join(list_profiles())}",
    )
    ap.add_argument(
        "--only",
        default=None,
        help="Comma-separated suite names to run.",
    )
    ap.add_argument(
        "--tag",
        default=None,
        help="Comma-separated suite tags to include (e.g. portable, clear-ls, tradeoffs).",
    )
    ap.add_argument(
        "--exclude-tag",
        default=None,
        help="Comma-separated suite tags to exclude (e.g. tradeoffs).",
    )
    ap.add_argument(
        "--track",
        choices=["stdio", "nvim", "all"],
        default="stdio",
        help="Execution track: stdio (Python client), nvim (headless Neovim), or all.",
    )
    ap.add_argument(
        "--strict",
        action="store_true",
        help="Treat UNSURE verdicts as FAIL (useful for single-server CI regression gates).",
    )
    ap.add_argument(
        "--verbose",
        "-v",
        action="store_true",
        help="Show every passing check in terminal output.",
    )
    ap.add_argument("--json", default=None, help="Write structured JSON report to PATH.")
    ap.add_argument("--markdown", default=None, help="Write Markdown comparison table to PATH.")
    ap.add_argument("--matrix", action="store_true", help="Print per-LSP-method conformance matrix.")
    ap.add_argument("--compare", nargs=2, metavar=("BEFORE", "AFTER"), default=None, help="Diff two JSON reports.")
    ap.add_argument("--audit-root", default=None, help="Run protocol invariant corpus fuzzer over Crystal project DIR.")
    ap.add_argument("--seconds", type=float, default=20.0, help="Duration in seconds for --audit-root (default: 20).")
    ap.add_argument("--per-file", type=int, default=12, help="Sampled positions per file for --audit-root (default: 12).")
    ap.add_argument("--seed", type=int, default=7, help="RNG seed for --audit-root (default: 7).")
    ap.add_argument("--review", default=None, metavar="REPORT.json", help="Inspect or adjudicate UNSURE items in a saved JSON report.")
    ap.add_argument("--adjudications", default=None, metavar="CACHE.json", help="Path to cached AI adjudications JSON.")
    ap.add_argument("--export-unsure", default=None, metavar="OUT.jsonl", help="Export uncached UNSURE prompts as JSONL (with --review).")
    ap.add_argument("--import-verdicts", default=None, metavar="IN.jsonl", help="Import `{key, verdict, reason}` JSONL into adjudication cache.")
    ap.add_argument("--review-cmd", default=None, metavar="CMD", help="Run shell command CMD on stdin prompt for each uncached UNSURE item.")
    ap.add_argument("--suggest-rules", action="store_true", help="Suggest Stage-1 normalizer rules from cached PASS_AI adjudications.")
    ap.add_argument("--list", action="store_true", help="List available suites and profiles.")
    args = ap.parse_args(argv)

    if args.list:
        print("Profiles:", ", ".join(list_profiles()))
        print("Suites:")
        for s in all_suites():
            only = f" [server_only={','.join(s.server_only)}]" if s.server_only else ""
            print(f"  - {s.name:16} fixture={s.fixture:14} tags={','.join(s.tags)}{only}")
        return 0

    if args.compare:
        print(compare_reports(args.compare[0], args.compare[1]))
        return 0

    if args.review or args.suggest_rules:
        cache_path = args.adjudications or os.path.join(
            os.path.dirname(os.path.abspath(__file__)), "adjudications.json"
        )
        cache = load_cache(cache_path)
        if args.review:
            with open(args.review, encoding="utf-8") as f:
                rep = json.load(f)
            if args.import_verdicts:
                n = import_verdicts_jsonl(args.import_verdicts, cache, cache_path, report=rep)
                print(f"Imported {n} verdict(s) into {cache_path}")
            if args.review_cmd:
                n = run_review_cmd(rep, cache, cache_path, args.review_cmd)
                print(f"Adjudicated {n} uncached UNSURE item(s) via review command")
            if args.export_unsure:
                n = export_unsure_jsonl(rep, cache, args.export_unsure)
                print(f"Exported {n} uncached UNSURE prompt(s) to {args.export_unsure}")
            print(format_adjudicated_report(rep, cache))
        if args.suggest_rules:
            print(suggest_normalizer_rules(cache))
        return 0

    servers = [s.strip() for s in args.server.split(",") if s.strip()]
    if args.audit_root:
        audit_results = []
        bad_audit = 0
        for srv_spec in servers:
            prof = load_profile(srv_spec)
            if not prof.resolve_binary():
                print(f"=== {prof.name}: SKIPPED (binary not found) ===")
                continue
            res = run_corpus_audit(
                prof,
                args.audit_root,
                seconds=args.seconds,
                per_file=args.per_file,
                seed=args.seed,
            )
            audit_results.append(res)
            print(format_audit_report(res))
            if not res["ok"]:
                bad_audit += 1
        if args.json:
            os.makedirs(os.path.dirname(os.path.abspath(args.json)), exist_ok=True)
            with open(args.json, "w", encoding="utf-8") as f:
                json.dump({"audits": audit_results}, f, indent=2)
            print(f"\nSaved audit JSON report to {args.json}")
        return 1 if bad_audit > 0 else 0

    suite_filter = [s.strip() for s in args.only.split(",") if s.strip()] if args.only else None
    tags = [t.strip() for t in args.tag.split(",") if t.strip()] if args.tag else None
    exclude_tags = [t.strip() for t in args.exclude_tag.split(",") if t.strip()] if args.exclude_tag else None

    report = run_all(
        server_names=servers,
        suite_filter=suite_filter,
        tags=tags,
        exclude_tags=exclude_tags,
        strict_unsure=args.strict,
        track=args.track,
    )

    print(format_terminal_report(report, verbose=args.verbose))
    if args.matrix:
        print("\n--- LSP Method Matrix ---")
        print(format_method_matrix(report))

    if args.json:
        os.makedirs(os.path.dirname(os.path.abspath(args.json)), exist_ok=True)
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(report, f, indent=2)
        print(f"\nSaved JSON report to {args.json}")

    if args.markdown:
        os.makedirs(os.path.dirname(os.path.abspath(args.markdown)), exist_ok=True)
        with open(args.markdown, "w", encoding="utf-8") as f:
            f.write(format_markdown_table(report) + "\n\n" + format_method_matrix(report) + "\n")
        print(f"Saved Markdown report to {args.markdown}")

    # Non-zero exit if any executed server had FAIL, ERROR, or PROTOCOL_FAIL.
    bad = 0
    for srv in report["servers"]:
        if srv.get("skipped_reason"):
            continue
        s = srv["summary"]
        bad += s["FAIL"] + s["ERROR"] + s["PROTOCOL_FAIL"]
    return 1 if bad > 0 else 0


if __name__ == "__main__":
    raise SystemExit(main())
