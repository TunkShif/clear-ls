from __future__ import annotations
"""clear-ls-specific compiler-facts and persistent-cache lifecycle suites."""
import os
import re
import time

from lsp_client import Client, SUITE_CAPABILITIES
from lsp_suite.assertions import CheckRecord, FAIL, PASS, SuiteSession
from lsp_suite.profiles import ServerProfile
from lsp_suite.runner import SuiteSpec, register_suite
from lsp_suite.types_norm import extract_hover_text


def _wait_log_match(log_path: str, pattern: str, timeout: float = 30.0) -> str | None:
    rx = re.compile(pattern)
    deadline = time.time() + timeout
    while time.time() < deadline:
        if os.path.isfile(log_path):
            with open(log_path, encoding="utf-8", errors="replace") as f:
                for line in f:
                    if rx.search(line):
                        return line.strip()
        time.sleep(0.15)
    return None


def _run_cache_two_pass(
    profile: ServerProfile,
    work: str,
    cache_dir: str,
    strict_unsure: bool,
) -> list[CheckRecord]:
    records: list[CheckRecord] = []
    entry = "src/demo.cr"
    env = profile.build_env(cache_dir=cache_dir)
    init_opts = dict(profile.init_options)
    init_opts["compiler"] = {"enabled": True, "debounceMs": 0}
    init_opts["cache"] = {"enabled": True}

    # Pass 1: cold cache + compiler facts populated.
    log1 = os.path.join(os.path.dirname(work), "pass1.log")
    c1 = Client(work, cmd=profile.build_cmd(log_path=log1), env=env, init_options=init_opts, capabilities=SUITE_CAPABILITIES)
    s1 = SuiteSession(c1, work, server_name=profile.name, log_path=log1, strict_unsure=strict_unsure)
    try:
        s1.open(entry)
        idx1 = _wait_log_match(log1, r"index ready", timeout=30.0)
        records.append(CheckRecord(
            "pass1 cold index ready",
            "lifecycle",
            PASS if idx1 and "local 0/2" in idx1 else FAIL,
            detail=idx1 or "no index ready line",
        ))
        facts1 = _wait_log_match(log1, r"compiler facts: [1-9]\d* methods", timeout=60.0)
        records.append(CheckRecord(
            "pass1 compiler facts exported",
            "lifecycle",
            PASS if facts1 else FAIL,
            detail=facts1 or "no compiler facts line",
        ))
    finally:
        c1.close()

    # Pass 2: warm cache on the same workspace + global cache; hover before any compiler check runs.
    log2 = os.path.join(os.path.dirname(work), "pass2.log")
    init_opts2 = dict(init_opts)
    init_opts2["compiler"] = {"enabled": True, "debounceMs": 60000}
    c2 = Client(work, cmd=profile.build_cmd(log_path=log2), env=env, init_options=init_opts2, capabilities=SUITE_CAPABILITIES)
    s2 = SuiteSession(c2, work, server_name=profile.name, log_path=log2, strict_unsure=strict_unsure)
    try:
        s2.open(entry)
        idx2 = _wait_log_match(log2, r"index ready", timeout=30.0)
        records.append(CheckRecord(
            "pass2 warm index cache hits",
            "lifecycle",
            PASS if idx2 and "local 2/2" in idx2 else FAIL,
            detail=idx2 or "no index ready line",
        ))
        facts2 = _wait_log_match(log2, r"compiler facts: [1-9]\d* methods", timeout=10.0)
        records.append(CheckRecord(
            "pass2 facts restored from cache",
            "lifecycle",
            PASS if facts2 else FAIL,
            detail=facts2 or "facts not restored",
        ))
        s2.check_hover("pass2 hover w from cached facts", entry, (3, 0), expect_type="Int32")
        records.extend(s2.records)
    finally:
        c2.close()

    return records


def _poll_hover_contains(s: SuiteSession, rel_path: str, pos: tuple[int, int], needle: str, timeout: float = 90.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        res = s.client.request("textDocument/hover", s.at(rel_path, pos[0], pos[1]), timeout=30.0)
        txt = extract_hover_text(res) or ""
        if needle in txt:
            return True
        time.sleep(0.4)
    return False


def _run_facts(s: SuiteSession) -> None:
    f = "src/app.cr"
    # Before compiler check: enum predicates and forward_missing_to work statically.
    s.check_hover("hover c (enum pred) static", f, (16, 0), expect_type="Bool")
    s.check_hover("hover red? static", f, (16, 16), expect_contains=["red?"])
    s.check_completion("complete Color::Red. has red?", f, (16, 15), expect_includes=["red?"])
    s.check_hover("hover d (forward_missing_to)", f, (17, 0), expect_type="String")
    s.check_definition("def upcase via forward_missing_to", f, (17, 22), expect_file="string.cr")

    # Wait for background stdlib facts export.
    exported = _poll_hover_contains(s, f, (14, 0), "Int8", timeout=90.0)
    s.record("stdlib facts export ready", "lifecycle", PASS if exported else FAIL, f"exported={exported}")

    s.check_hover("hover a after stdlib export", f, (14, 0), expect_type="Int8")
    s.check_hover("hover to_i8 after export", f, (14, 16), expect_type="Int8")
    s.check_hover("hover b (1 + 2)", f, (15, 0), expect_type="Int32")
    s.check_hover("hover e (HTTP::Client.get)", f, (18, 0), expect_contains=["Response"])
    s.check_completion("complete HTTP::Client. has get", f, (18, 17), expect_includes=["get"])

    if s.log_path:
        line = _wait_log_match(s.log_path, r"stdlib facts:", timeout=5.0)
        s.record("log shows stdlib facts", "lifecycle", PASS if line else FAIL, line or "missing stdlib facts log")


def _run_factbodies(s: SuiteSession) -> None:
    f = "src/app.cr"
    if s.log_path:
        facts_line = _wait_log_match(s.log_path, r"compiler facts: [1-9]\d* methods", timeout=60.0)
        s.record("compiler fact bodies ready", "lifecycle", PASS if facts_line else FAIL, facts_line or "no compiler facts log")
    else:
        ready = _poll_hover_contains(s, f, (18, 14), "Int32", timeout=60.0)
        s.record("compiler fact bodies ready", "lifecycle", PASS if ready else FAIL, f"ready={ready}")
    s.check_hover("hover s (delegate body)", f, (16, 0), expect_type="Int32")
    s.check_hover("hover w ({% for %} body)", f, (17, 0), expect_type="Int32")
    # Known gap (#75/#76): `delegate each` expands with splat-yield forwarding
    # (`yield *yield_args`), so `i` stays UNSURE until splat-yield inference lands.
    s.check_hover("hover block arg i", f, (18, 14), expect_type="Int32")


register_suite(
    SuiteSpec(
        "cache",
        "cache",
        fn=lambda _s: None,
        entry_file="src/demo.cr",
        tags=("clear-ls", "lifecycle"),
        server_only=("clear-ls",),
        passes=2,
        custom_runner=_run_cache_two_pass,
    )
)
register_suite(
    SuiteSpec(
        "facts",
        "facts",
        _run_facts,
        entry_file="src/app.cr",
        tags=("clear-ls", "lifecycle"),
        server_only=("clear-ls",),
        init_options_override={"compiler": {"enabled": True, "debounceMs": 0}},
        needs_log=True,
    )
)
register_suite(
    SuiteSpec(
        "factbodies",
        "factbodies",
        _run_factbodies,
        entry_file="src/app.cr",
        tags=("clear-ls", "lifecycle"),
        server_only=("clear-ls",),
        init_options_override={"compiler": {"enabled": True, "debounceMs": 0}},
        needs_log=True,
    )
)
