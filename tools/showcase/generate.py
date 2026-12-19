#!/usr/bin/env python3
from __future__ import annotations
"""Generate real-LSP visual showcase assets (PNG & animated GIF) for docs/showcase.md.

Usage:
  python3 tools/showcase/generate.py
  python3 tools/showcase/generate.py --only hover-docs,completion-do-snippet
  python3 tools/showcase/generate.py --list
"""

import argparse
import sys
import time
from pathlib import Path

SHOWCASE_DIR = Path(__file__).resolve().parent
REPO_ROOT = SHOWCASE_DIR.parent.parent
if str(SHOWCASE_DIR) not in sys.path:
    sys.path.insert(0, str(SHOWCASE_DIR))

from lsp_export import ShowcaseSession  # noqa: E402
from scenarios import DIAG_FIXTURE_DIR, FIXTURES_DIR, SCENARIOS  # noqa: E402


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate clear-ls showcase assets.")
    parser.add_argument(
        "--only",
        help="Comma-separated list of scenario IDs to generate (default: all).",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=REPO_ROOT / "docs" / "assets" / "showcase",
        help="Output directory for generated PNG/GIF files.",
    )
    parser.add_argument(
        "--list",
        action="store_true",
        help="List all registered showcase scenarios and exit.",
    )
    args = parser.parse_args()

    if args.list:
        for sc in SCENARIOS.values():
            print(f"{sc.id:26s} -> {sc.output:28s} ({sc.title})")
        return 0

    if args.only:
        ids = [s.strip() for s in args.only.split(",") if s.strip()]
        unknown = [i for i in ids if i not in SCENARIOS]
        if unknown:
            print(f"Unknown scenario(s): {', '.join(unknown)}", file=sys.stderr)
            return 2
        selected = [SCENARIOS[i] for i in ids]
    else:
        selected = list(SCENARIOS.values())

    args.out_dir.mkdir(parents=True, exist_ok=True)
    t0 = time.time()

    # Reuse one static LSP session for all non-compiler scenarios, and one
    # compiler-enabled session for diagnostics scenarios.
    static_scenarios = [s for s in selected if not s.needs_compiler]
    compiler_scenarios = [s for s in selected if s.needs_compiler]

    if static_scenarios:
        sess = ShowcaseSession(FIXTURES_DIR, compiler=False)
        try:
            print(f"Using {sess.binary} (v{sess.version})")
            for sc in static_scenarios:
                ts = time.time()
                summary = sc.fn(sess, args.out_dir)
                out_file = args.out_dir / sc.output
                kb = out_file.stat().st_size / 1024 if out_file.exists() else 0
                print(
                    f"  [ok] {sc.id:24s} -> {sc.output:28s} "
                    f"({kb:5.1f} KiB, {time.time() - ts:.2f}s)  {summary}"
                )
        finally:
            sess.close()

    if compiler_scenarios:
        sess = ShowcaseSession(DIAG_FIXTURE_DIR, compiler=True)
        try:
            for sc in compiler_scenarios:
                ts = time.time()
                summary = sc.fn(sess, args.out_dir)
                out_file = args.out_dir / sc.output
                kb = out_file.stat().st_size / 1024 if out_file.exists() else 0
                print(
                    f"  [ok] {sc.id:24s} -> {sc.output:28s} "
                    f"({kb:5.1f} KiB, {time.time() - ts:.2f}s)  {summary}"
                )
        finally:
            sess.close()

    print(f"Generated {len(selected)} showcase asset(s) in {time.time() - t0:.2f}s -> {args.out_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
