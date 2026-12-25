"""Suite registry, workspace isolation, readiness sync, and execution engine."""
from collections.abc import Callable
from dataclasses import dataclass, field
import os
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any

TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if TOOLS_DIR not in sys.path:
    sys.path.insert(0, TOOLS_DIR)

from lsp_client import Client, SUITE_CAPABILITIES  # noqa: E402
from lsp_suite.assertions import CheckRecord, ERROR, SuiteSession  # noqa: E402
from lsp_suite.profiles import REPO_ROOT, ServerProfile, load_profile  # noqa: E402
from lsp_suite.report import collect_unsure, summarize_records  # noqa: E402

FIXTURES_DIR = os.path.join(TOOLS_DIR, "fixtures")


@dataclass
class SuiteSpec:
    name: str
    fixture: str
    fn: Callable[[SuiteSession], None]
    entry_file: str = "src/app.cr"
    tags: tuple[str, ...] = ("portable",)
    server_only: tuple[str, ...] = ()
    init_options_override: dict[str, Any] = field(default_factory=dict)
    needs_log: bool = False
    passes: int = 1
    # Multi-pass hooks get called via `run_custom` when `passes > 1`.
    custom_runner: Callable[[ServerProfile, str, str, bool], list[CheckRecord]] | None = None


_REGISTRY: dict[str, SuiteSpec] = {}


def register_suite(spec: SuiteSpec) -> SuiteSpec:
    _REGISTRY[spec.name] = spec
    return spec


def all_suites() -> list[SuiteSpec]:
    # Ensure built-in cases are imported when querying registry.
    import lsp_suite.cases  # noqa: F401
    return list(_REGISTRY.values())


def _wait_ready(client: Client, profile: ServerProfile, session: SuiteSession, entry_file: str) -> None:
    """Runs the profile's readiness handshake on *entry_file*."""
    full = session.abs_path(entry_file)
    if profile.readiness == "progress_or_documentSymbol":
        client.wait_progress_done(timeout=15.0, settle=0.2, start_timeout=1.0)
    elif profile.readiness == "diagnostics_or_documentSymbol":
        # Servers like crystalline compile on didOpen and emit publishDiagnostics
        # (sometimes without $/progress); wait briefly for diagnostics before probing.
        client.wait_diagnostics(full, timeout=5.0)
    if client.supports("documentSymbolProvider"):
        try:
            client.request(
                "textDocument/documentSymbol",
                {"textDocument": {"uri": "file://" + full}},
                timeout=60.0,
            )
        except Exception:
            pass
    elif profile.readiness in ("progress_or_documentSymbol", "diagnostics_or_documentSymbol"):
        time.sleep(0.3)


def run_suite_on_server(
    spec: SuiteSpec,
    profile: ServerProfile,
    *,
    strict_unsure: bool = False,
) -> dict[str, Any]:
    t0 = time.perf_counter()
    if spec.server_only and profile.name not in spec.server_only:
        return {
            "name": spec.name,
            "track": "stdio",
            "skipped_reason": f"server_only={list(spec.server_only)}",
            "elapsed_s": 0.0,
            "summary": summarize_records([]),
            "checks": [],
        }

    fixture_src = os.path.join(FIXTURES_DIR, spec.fixture)
    if not os.path.isdir(fixture_src):
        rec = CheckRecord(spec.name, "fixture", ERROR, detail=f"missing fixture dir {fixture_src}")
        checks = [rec.to_dict()]
        return {
            "name": spec.name,
            "track": "stdio",
            "elapsed_s": round(time.perf_counter() - t0, 3),
            "summary": summarize_records(checks),
            "checks": checks,
        }

    tmp_root = tempfile.mkdtemp(prefix=f"lsp-suite-{spec.name}-")
    work = os.path.join(tmp_root, "work")
    cache_dir = os.path.join(tmp_root, "cache")
    os.makedirs(cache_dir, exist_ok=True)
    shutil.copytree(fixture_src, work, ignore=shutil.ignore_patterns(".clear-ls"))
    work = os.path.realpath(work)

    try:
        if spec.custom_runner is not None:
            records = spec.custom_runner(profile, work, cache_dir, strict_unsure)
            checks = [r.to_dict() for r in records]
            return {
                "name": spec.name,
                "track": "stdio",
                "elapsed_s": round(time.perf_counter() - t0, 3),
                "summary": summarize_records(checks),
                "checks": checks,
            }

        log_path = os.path.join(tmp_root, "server.log") if spec.needs_log else None
        stderr_path = os.path.join(tmp_root, "stderr.log")
        init_opts = dict(profile.init_options)
        if spec.init_options_override and profile.name == "clear-ls":
            for k, v in spec.init_options_override.items():
                init_opts[k] = v

        cmd = profile.build_cmd(log_path=log_path)
        env = profile.build_env(cache_dir=cache_dir)
        client = Client(
            work,
            cmd=cmd,
            env=env,
            init_options=init_opts,
            capabilities=SUITE_CAPABILITIES,
            stderr_path=stderr_path,
        )
        session = SuiteSession(
            client,
            work,
            server_name=profile.name,
            log_path=log_path,
            strict_unsure=strict_unsure,
        )
        try:
            if spec.entry_file and os.path.isfile(session.abs_path(spec.entry_file)):
                session.open(spec.entry_file)
                _wait_ready(client, profile, session, spec.entry_file)
            spec.fn(session)
        except Exception as exc:
            session.record(f"{spec.name}:exception", "suite", ERROR, f"{type(exc).__name__}: {exc}")
        finally:
            client.close()

        checks = [r.to_dict() for r in session.records]
        return {
            "name": spec.name,
            "track": "stdio",
            "elapsed_s": round(time.perf_counter() - t0, 3),
            "summary": summarize_records(checks),
            "checks": checks,
        }
    finally:
        shutil.rmtree(tmp_root, ignore_errors=True)


def run_all(
    *,
    server_names: list[str],
    suite_filter: list[str] | None = None,
    tags: list[str] | None = None,
    exclude_tags: list[str] | None = None,
    strict_unsure: bool = False,
    track: str = "stdio",
) -> dict[str, Any]:
    suites = all_suites()
    if suite_filter:
        wanted = set(suite_filter)
        suites = [s for s in suites if s.name in wanted]
    if tags:
        wanted_tags = set(tags)
        suites = [s for s in suites if wanted_tags.intersection(s.tags)]
    if exclude_tags:
        blocked_tags = set(exclude_tags)
        suites = [s for s in suites if not blocked_tags.intersection(s.tags)]

    server_results: list[dict[str, Any]] = []
    for srv_spec in server_names:
        profile = load_profile(srv_spec)
        binary = profile.resolve_binary()
        if not binary:
            server_results.append({
                "name": profile.name,
                "skipped_reason": f"binary not found ({profile.build_cmd()[0]})",
                "elapsed_s": 0.0,
                "summary": summarize_records([]),
                "suites": [],
            })
            continue

        t0 = time.perf_counter()
        suite_outputs: list[dict[str, Any]] = []
        if track in ("stdio", "all"):
            for spec in suites:
                suite_outputs.append(
                    run_suite_on_server(spec, profile, strict_unsure=strict_unsure)
                )
        if track in ("nvim", "all"):
            suite_outputs.extend(
                run_nvim_track(profile, suite_filter=suite_filter)
            )
        all_checks = [c for so in suite_outputs for c in so.get("checks", [])]
        server_results.append({
            "name": profile.name,
            "binary": binary,
            "elapsed_s": round(time.perf_counter() - t0, 3),
            "summary": summarize_records(all_checks),
            "suites": suite_outputs,
        })

    report: dict[str, Any] = {
        "meta": {
            "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "platform": sys.platform,
            "track": track,
            "strict_unsure": strict_unsure,
            "repo": REPO_ROOT,
        },
        "servers": server_results,
    }
    report["unsure_queue"] = collect_unsure(report)
    return report


NVIM_CHECKS_DEFAULT = [
    "editing",
    "snippets",
    "navigation",
    "annotations",
    "multiroot",
    "progress",
    "compiler",
    "entries",
]


def run_nvim_track(
    profile: ServerProfile,
    *,
    suite_filter: list[str] | None = None,
) -> list[dict[str, Any]]:
    """Executes headless Neovim E2E checks via tools/nvim/run.sh and parses JSON reports."""
    import json

    names = list(NVIM_CHECKS_DEFAULT)
    if suite_filter:
        wanted = set(suite_filter)
        names = [n for n in names if n in wanted]

    run_sh = os.path.join(TOOLS_DIR, "nvim", "run.sh")
    out: list[dict[str, Any]] = []
    for name in names:
        # Clear-ls specific nvim checks skip on external servers.
        if profile.name != "clear-ls" and name in ("snippets", "multiroot", "progress", "compiler", "entries"):
            out.append({
                "name": f"nvim:{name}",
                "track": "nvim",
                "skipped_reason": "server_only=['clear-ls']",
                "elapsed_s": 0.0,
                "summary": summarize_records([]),
                "checks": [],
            })
            continue

        t0 = time.perf_counter()
        tmp_rep = tempfile.NamedTemporaryFile(prefix=f"nvim-{name}-", suffix=".json", delete=False)
        rep_path = tmp_rep.name
        tmp_rep.close()
        env = os.environ.copy()
        env["NVIM_REPORT_JSON"] = rep_path
        env["LSP_SERVER_NAME"] = profile.name
        env["LSP_CMD_JSON"] = json.dumps(profile.build_nvim_cmd(log_path="__LOG__"))
        try:
            proc = subprocess.run(
                [run_sh, name],
                cwd=REPO_ROOT,
                env=env,
                capture_output=True,
                text=True,
                timeout=180,
            )
            checks: list[dict[str, Any]] = []
            if os.path.isfile(rep_path) and os.path.getsize(rep_path) > 0:
                with open(rep_path, encoding="utf-8") as f:
                    data = json.load(f)
                checks = data.get("checks", [])
            if not checks:
                status = "PASS" if proc.returncode == 0 else ERROR
                detail = (proc.stderr or proc.stdout).strip().splitlines()[-1:] or [""]
                checks = [CheckRecord(f"nvim:{name}", "nvim", status, detail=detail[0][:160]).to_dict()]
            out.append({
                "name": f"nvim:{name}",
                "track": "nvim",
                "elapsed_s": round(time.perf_counter() - t0, 3),
                "summary": summarize_records(checks),
                "checks": checks,
            })
        except Exception as exc:
            checks = [CheckRecord(f"nvim:{name}", "nvim", ERROR, detail=str(exc)).to_dict()]
            out.append({
                "name": f"nvim:{name}",
                "track": "nvim",
                "elapsed_s": round(time.perf_counter() - t0, 3),
                "summary": summarize_records(checks),
                "checks": checks,
            })
        finally:
            try:
                os.unlink(rep_path)
            except OSError:
                pass
    return out
