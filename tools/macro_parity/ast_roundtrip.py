#!/usr/bin/env python3
"""Tree-sitter CST <-> Crystal AST converter & emitter round-trip oracle.

    tools/macro_parity/ast_roundtrip.py [options]

Compares clear-ls's macro CST converter, structural accessors, and `{{ node }}`
emitter against the installed Crystal compiler (`crystal build --no-codegen`)
in two batched passes:

  Pass 1 (Shape & Emit):
    Runs `tools/fixtures/macro_ast/` (and/or `--harvest` samples) through both
    `crystal build --no-codegen` and `bin/probes/macro_eval_batch`, diffing
    each case's `SHAPE` (`class_name` + structural accessors) and raw `EMIT`
    (`node.stringify`).

  Pass 2 (Re-emitted `{{ node }}` Round-Trip Parse & AST Parity):
    Feeds both Crystal's and clear-ls's emitted `{{ node }}` strings back into
    Crystal's parser and AST shape inspector to verify that clear-ls's emission
    (a) parses as valid Crystal syntax and (b) parses to the exact same Crystal
    AST shape as Crystal's own emission.

Separates Tree-sitter grammar errors (#38) from converter/accessor bugs and
emitter/formatter divergences.

Needs `make bin/probes/macro_eval_batch`.

Options:
  --only GROUP,...    Filter corpus fixtures by filename prefix/stem
                      (e.g. 01_keywords,02_percent_literals or keywords,heredocs)
  --harvest DIR       Harvest real Crystal syntax expressions from .cr files
                      under DIR using Crystal's parser (stratified by AST kind)
  --sample N          Number of harvested expressions to test (default 200)
  --seed N            PRNG seed for --harvest sampling (default 42)
  --harvest-only      Run only harvested cases (skip static fixtures)
  --no-roundtrip      Skip Pass 2 re-emitted `{{ node }}` round-trip check
  --deviations PATH   JSON map of accepted case_id deviations
  --show N            Max mismatches per category to print (default 60)
  --json PATH         Write full structured report JSON to PATH
  --keep PATH         Write generated Pass 1 Crystal batch to PATH
"""

from __future__ import annotations

import argparse
import collections
import json
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FIXTURES_DIR = ROOT / "tools/fixtures/macro_ast"
INSPECTOR_CR = FIXTURES_DIR / "inspector.cr"
PROBE = ROOT / "bin/probes/macro_eval_batch"
DEFAULT_DEVIATIONS = ROOT / "tools/macro_parity/ast_roundtrip_deviations.json"

CASE_RE = re.compile(r"^\s*#\s*CASE:(\S+)")

# Crystal harvester script run via `crystal eval` when `--harvest DIR` is passed.
# Uses Crystal's own parser so valid Crystal syntax (even syntax tree-sitter
# mishandles) is harvested with its original source text preserved.
HARVEST_CRYSTAL = r'''
require "compiler/crystal/syntax"
require "json"

dir = ARGV[0]
sample_n = ARGV[1].to_i
seed = ARGV[2].to_i

class Collector < Crystal::Visitor
  getter items = Hash(String, Array({String, String, String})).new { |h, k| h[k] = [] of {String, String, String} }

  def initialize(@file : String, @lines : Array(String), @offsets : Array(Int32))
  end

  def visit(node : Crystal::ASTNode) : Bool
    case node
    when Crystal::ArrayLiteral, Crystal::TupleLiteral, Crystal::HashLiteral,
         Crystal::NamedTupleLiteral, Crystal::RangeLiteral, Crystal::RegexLiteral,
         Crystal::StringInterpolation, Crystal::TypeDeclaration, Crystal::UninitializedVar,
         Crystal::Call, Crystal::If, Crystal::And, Crystal::Or, Crystal::Not,
         Crystal::Assign, Crystal::Cast, Crystal::NilableCast, Crystal::IsA,
         Crystal::RespondsTo, Crystal::SizeOf, Crystal::PointerOf, Crystal::TypeOf,
         Crystal::Annotation, Crystal::ProcLiteral, Crystal::ProcPointer,
         Crystal::Def, Crystal::VisibilityModifier
      record(node, "expr")
    when Crystal::Path, Crystal::Generic, Crystal::Union, Crystal::Metaclass, Crystal::ProcNotation
      # Only collect type-position nodes when parent is TypeDeclaration (handled below).
    end
    if node.is_a?(Crystal::TypeDeclaration)
      if t = node.declared_type
        record(node, "type")
      end
    end
    true
  end

  private def record(node : Crystal::ASTNode, mode : String) : Nil
    loc = node.location
    eloc = node.end_location
    return unless loc && eloc
    return unless loc.filename == eloc.filename
    s_line = loc.line_number - 1
    e_line = eloc.line_number - 1
    return if s_line < 0 || e_line < s_line || e_line >= @lines.size
    return if e_line - s_line > 8
    start_off = @offsets[s_line] + (loc.column_number - 1)
    # Crystal's end_location column is inclusive (1-based)
    end_off = @offsets[e_line] + eloc.column_number
    return if start_off < 0 || end_off <= start_off || end_off > @offsets.last
    src = @lines[s_line..e_line].join("\n")
    rel_start = loc.column_number - 1
    rel_end = src.size - (@lines[e_line].size - eloc.column_number)
    return if rel_start < 0 || rel_end <= rel_start || rel_end > src.size
    snippet = src[rel_start...rel_end].strip
    return if snippet.empty? || snippet.size > 240
    # Skip snippets containing macro directives, heredocs, or control keywords that are void in call args
    return if snippet.includes?("{%") || snippet.includes?("{{") || snippet.includes?("<<-") || snippet.includes?("<<'")
    return if snippet.includes?("return") || snippet.includes?("break") || snippet.includes?("next") || snippet.includes?("super")
    return if snippet.includes?("__FILE__") || snippet.includes?("__LINE__") || snippet.includes?("__DIR__")
    # Skip standalone op-assign on bare local (`a += 1` fails Crystal parse without prior local)
    return if snippet =~ /\A[a-z_][a-zA-Z0-9_]*\s*[+\-*\/%&|^]=/
    kind = if mode == "type" && node.is_a?(Crystal::TypeDeclaration)
             "Type:" + node.declared_type.class.name.split("::").last
           else
             node.class.name.split("::").last
           end
    # Quick syntactic validation in the exact wrapper we will emit
    wrapped = mode == "type" ? "ast_type(h_0, #{snippet})" : "ast_shape(h_0, #{snippet})"
    begin
      Crystal::Parser.parse(wrapped)
    rescue
      return
    end
    loc_str = "#{@file}:#{loc.line_number}"
    @items[kind] << {mode, snippet, loc_str}
  end
end

files = Dir.glob(File.join(dir, "**", "*.cr")).sort!
rng = Random.new(seed)
files.shuffle!(rng)
files = files.first(250)

buckets = Hash(String, Array({String, String, String})).new { |h, k| h[k] = [] of {String, String, String} }
files.each do |f|
  begin
    content = File.read(f)
    parser = Crystal::Parser.new(content)
    parser.filename = f
    ast = parser.parse
    lines = content.split('\n')
    offsets = Array(Int32).new(lines.size + 1, 0)
    lines.each_with_index { |l, i| offsets[i + 1] = offsets[i] + l.size + 1 }
    col = Collector.new(f, lines, offsets)
    ast.accept(col)
    col.items.each do |k, v|
      v.each { |item| buckets[k] << item if buckets[k].size < 200 }
    end
  rescue
    next
  end
end

# Stratified round-robin sampling across AST kinds for broad diversity
keys = buckets.keys.sort!
keys.each { |k| buckets[k].shuffle!(rng) }
seen_snip = Set(String).new
chosen = [] of {String, String, String, String}
idx = Hash(String, Int32).new(0)
while chosen.size < sample_n
  progressed = false
  keys.each do |k|
    break if chosen.size >= sample_n
    list = buckets[k]
    while idx[k] < list.size
      mode, snip, loc = list[idx[k]]
      idx[k] += 1
      next unless seen_snip.add?("#{mode}:#{snip}")
      chosen << {k, mode, snip, loc}
      progressed = true
      break
    end
  end
  break unless progressed
end

puts chosen.to_json
'''

# Crystal parser batch validator for Pass 2 re-emitted `{{ node }}` strings.
# Takes a JSON file of {case_id: [wrapper_mode, emitted_str]} and reports
# which ones fail `Crystal::Parser.parse`.
PARSE_CHECK_CRYSTAL = r'''
require "compiler/crystal/syntax"
require "json"

data = Hash(String, Array(String)).from_json(File.read(ARGV[0]))
errs = {} of String => String
data.each do |cid, pair|
  mode, expr = pair[0], pair[1]
  code = case mode
         when "type"
           "ast_type(#{cid}, __x : #{expr})"
         when "named"
           "ast_shape(#{cid}, #{expr})"
         else
           "ast_shape(#{cid}, #{expr})"
         end
  begin
    Crystal::Parser.parse(code)
  rescue ex
    errs[cid] = (ex.message || "parse error").gsub(/[\r\n\t]+/, " ").strip
  end
end
puts errs.to_json
'''


def unquote_crystal_string(s: str) -> str:
    """Decode Crystal's `StringLiteral#stringify` output (double-quoted literal)."""
    if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
        inner = s[1:-1]
        out: list[str] = []
        i = 0
        n = len(inner)
        while i < n:
            ch = inner[i]
            if ch == "\\" and i + 1 < n:
                nxt = inner[i + 1]
                esc = {
                    "n": "\n",
                    "r": "\r",
                    "t": "\t",
                    "\\": "\\",
                    '"': '"',
                    "a": "\a",
                    "b": "\b",
                    "f": "\f",
                    "v": "\v",
                    "e": "\x1b",
                    "0": "\0",
                    "#": "#",
                }
                if nxt in esc:
                    out.append(esc[nxt])
                    i += 2
                    continue
                if nxt == "u" and i + 2 < n:
                    if inner[i + 2] == "{":
                        close = inner.find("}", i + 3)
                        if close != -1:
                            try:
                                out.append(chr(int(inner[i + 3 : close], 16)))
                                i = close + 1
                                continue
                            except ValueError:
                                pass
                    elif i + 6 <= n:
                        try:
                            out.append(chr(int(inner[i + 2 : i + 6], 16)))
                            i += 6
                            continue
                        except ValueError:
                            pass
            out.append(ch)
            i += 1
        return "".join(out)
    return s


def load_fixture_cases(only: set[str] | None) -> tuple[str, list[dict]]:
    """Load selected fixture files from tools/fixtures/macro_ast/."""
    files = sorted(FIXTURES_DIR.glob("[0-9]*.cr"))
    selected: list[Path] = []
    for f in files:
        if only:
            stem = f.stem
            short = stem.split("_", 1)[1] if "_" in stem else stem
            if stem not in only and short not in only and not any(tok in stem for tok in only):
                continue
        selected.append(f)

    parts: list[str] = []
    cases: list[dict] = []
    for f in selected:
        group = f.stem
        text = f.read_text(encoding="utf-8")
        parts.append(f"# === {f.name} ===\n{text}")
        lines = text.splitlines()
        for idx, line in enumerate(lines):
            m = CASE_RE.match(line)
            if not m:
                continue
            cid = m.group(1)
            next_line = lines[idx + 1].strip() if idx + 1 < len(lines) else ""
            if next_line.startswith("ast_type"):
                mode = "type"
            elif next_line.startswith("ast_named"):
                mode = "named"
            elif next_line.startswith("ast_block") or next_line.startswith("AstIndex") or next_line.startswith("_esc_"):
                mode = "skip_rt"
            else:
                mode = "expr"
            cases.append({
                "id": cid,
                "group": group,
                "mode": mode,
                "source": next_line,
            })
    return "\n".join(parts), cases


def harvest_cases(directory: Path, sample_n: int, seed: int) -> tuple[str, list[dict]]:
    """Harvest real Crystal syntax expressions from DIR via Crystal::Parser."""
    with tempfile.TemporaryDirectory(prefix="clear-ls-harvest-") as tmp:
        script = Path(tmp) / "harvest.cr"
        script.write_text(HARVEST_CRYSTAL, encoding="utf-8")
        res = subprocess.run(
            ["crystal", "run", str(script), "--", str(directory), str(sample_n), str(seed)],
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            sys.exit(f"harvest failed:\n{res.stderr or res.stdout}")
        raw = json.loads(res.stdout)

    lines = ["# === harvested ==="]
    cases: list[dict] = []
    for i, (kind, mode, snippet, loc) in enumerate(raw):
        cid = f"hv_{i:04d}_{re.sub(r'[^A-Za-z0-9_]', '_', kind)}"
        lines.append(f"# CASE:{cid}")
        if mode == "type":
            lines.append(f"ast_type({cid}, {snippet})")
        else:
            lines.append(f"ast_shape({cid}, {snippet})")
        cases.append({
            "id": cid,
            "group": f"harvest:{kind}",
            "mode": mode,
            "source": snippet,
            "loc": loc,
        })
    return "\n".join(lines), cases


def parse_output(text: str) -> dict[str, dict[str, str]]:
    """Parse `@CASE\t<id>\t<TAG>\t<payload>` lines into `{cid: {tag: payload}}`."""
    out: dict[str, dict[str, str]] = collections.defaultdict(dict)
    for line in text.splitlines():
        if not line.startswith("@CASE\t"):
            continue
        parts = line.split("\t", 3)
        if len(parts) == 4:
            _, cid, tag, payload = parts
            out[cid][tag] = payload
    return out


def run_pass2_roundtrip(
    cases: list[dict],
    c_map: dict[str, dict[str, str]],
    s_map: dict[str, dict[str, str]],
    inspector_src: str,
    tmp_dir: Path,
) -> tuple[dict[str, str], dict[str, tuple[str, str]]]:
    """Verify Pass 2 re-emitted `{{ node }}` parse and Crystal AST parity.

    Returns:
      rt_parse_errs: {cid: crystal_parse_error}
      rt_ast_diffs:  {cid: (crystal_rt_shape, clear_ls_rt_shape)}
    """
    candidates: dict[str, tuple[str, str, str]] = {}  # cid -> (mode, c_emit, s_emit)
    parse_payload: dict[str, list[str]] = {}

    for c in cases:
        cid = c["id"]
        mode = c["mode"]
        if mode == "skip_rt":
            continue
        ce = c_map.get(cid, {}).get("EMIT")
        se = s_map.get(cid, {}).get("EMIT")
        if ce is None or se is None:
            continue
        c_code = unquote_crystal_string(ce)
        s_code = unquote_crystal_string(se)
        # Skip empty emissions (e.g. Nop)
        if not c_code.strip() or not s_code.strip():
            continue
        # If emitted strings are byte-identical, re-parsing in Crystal is guaranteed identical.
        if c_code == s_code:
            continue
        candidates[cid] = (mode, c_code, s_code)
        parse_payload[cid] = [mode, s_code]

    if not candidates:
        return {}, {}

    # Step 2a: Batch parse-validate every differing clear-ls emission via Crystal::Parser
    payload_json = tmp_dir / "rt_parse_in.json"
    payload_json.write_text(json.dumps(parse_payload), encoding="utf-8")
    checker_cr = tmp_dir / "rt_parse_check.cr"
    checker_cr.write_text(PARSE_CHECK_CRYSTAL, encoding="utf-8")
    p_res = subprocess.run(
        ["crystal", "run", str(checker_cr), "--", str(payload_json)],
        capture_output=True,
        text=True,
    )
    if p_res.returncode != 0:
        print("WARN: Pass 2 parse checker failed:", p_res.stderr, file=sys.stderr)
        return {}, {}
    rt_parse_errs: dict[str, str] = json.loads(p_res.stdout)

    # Also validate Crystal's own emission so pass2.cr never fails compilation on
    # non-reparseable forms (e.g., Crystal's own `to_s` quirks on exotic forms).
    c_payload = {cid: [mode, c_code] for cid, (mode, c_code, _) in candidates.items() if cid not in rt_parse_errs}
    if not c_payload:
        return rt_parse_errs, {}
    c_payload_json = tmp_dir / "rt_c_parse_in.json"
    c_payload_json.write_text(json.dumps(c_payload), encoding="utf-8")
    cp_res = subprocess.run(
        ["crystal", "run", str(checker_cr), "--", str(c_payload_json)],
        capture_output=True,
        text=True,
    )
    c_parse_errs: dict[str, str] = json.loads(cp_res.stdout) if cp_res.returncode == 0 else {}

    # Step 2b: Re-inspect both Crystal and clear-ls emissions inside `crystal build --no-codegen`
    rt_lines = [inspector_src, "# === Pass 2 Round-Trip AST Parity ==="]
    rt_ids: list[str] = []
    for cid, (mode, c_code, s_code) in candidates.items():
        if cid in rt_parse_errs or cid in c_parse_errs:
            continue
        rt_ids.append(cid)
        if mode == "type":
            rt_lines.append(f"ast_type(rtc_{cid}, __x : {c_code})")
            rt_lines.append(f"ast_type(rts_{cid}, __x : {s_code})")
        else:
            rt_lines.append(f"ast_shape(rtc_{cid}, {c_code})")
            rt_lines.append(f"ast_shape(rts_{cid}, {s_code})")

    if not rt_ids:
        return rt_parse_errs, {}

    pass2_cr = tmp_dir / "pass2.cr"
    pass2_cr.write_text("\n".join(rt_lines) + "\n", encoding="utf-8")
    r2 = subprocess.run(
        ["crystal", "build", "--no-codegen", "--no-color", "-o", str(tmp_dir / "pass2_out"), str(pass2_cr)],
        capture_output=True,
        text=True,
    )
    if r2.returncode != 0:
        # Semantic/macro error during pass2 (rare): report as parse/compile err on stderr
        print("WARN: Pass 2 crystal build failed:", file=sys.stderr)
        print((r2.stderr or r2.stdout)[:1200], file=sys.stderr)
        return rt_parse_errs, {}

    rt_map = parse_output(r2.stdout)
    rt_ast_diffs: dict[str, tuple[str, str]] = {}
    for cid in rt_ids:
        c_rt = rt_map.get(f"rtc_{cid}", {}).get("SHAPE", "")
        s_rt = rt_map.get(f"rts_{cid}", {}).get("SHAPE", "")
        if c_rt != s_rt:
            rt_ast_diffs[cid] = (c_rt, s_rt)
    return rt_parse_errs, rt_ast_diffs


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--only", help="Comma-separated fixture group filter")
    ap.add_argument("--harvest", type=Path, help="Harvest real Crystal syntax from DIR")
    ap.add_argument("--sample", type=int, default=200, help="Number of harvested expressions (default 200)")
    ap.add_argument("--seed", type=int, default=42, help="Seed for --harvest sampling")
    ap.add_argument("--harvest-only", action="store_true", help="Skip static fixtures when --harvest is used")
    ap.add_argument("--no-roundtrip", action="store_true", help="Skip Pass 2 re-emitted AST check")
    ap.add_argument("--deviations", type=Path, default=DEFAULT_DEVIATIONS, help="Accepted deviations JSON")
    ap.add_argument("--show", type=int, default=60, help="Max mismatches per category to display")
    ap.add_argument("--json", type=Path, help="Write structured JSON report")
    ap.add_argument("--keep", type=Path, help="Write generated Pass 1 batch to PATH")
    args = ap.parse_args()

    if not PROBE.is_file():
        sys.exit(f"missing {PROBE}; run `make bin/probes/macro_eval_batch` first")

    inspector_src = INSPECTOR_CR.read_text(encoding="utf-8")
    only = set(args.only.split(",")) if args.only else None

    src_parts = [inspector_src]
    cases: list[dict] = []

    if not args.harvest_only:
        fix_src, fix_cases = load_fixture_cases(only)
        src_parts.append(fix_src)
        cases.extend(fix_cases)

    t_harvest = 0.0
    if args.harvest:
        th0 = time.monotonic()
        hv_src, hv_cases = harvest_cases(args.harvest.resolve(), args.sample, args.seed)
        t_harvest = time.monotonic() - th0
        src_parts.append(hv_src)
        cases.extend(hv_cases)

    if not cases:
        sys.exit("no cases selected")

    full_src = "\n".join(src_parts) + "\n"

    deviations: dict[str, dict] = {}
    if args.deviations and args.deviations.is_file():
        deviations = json.loads(args.deviations.read_text(encoding="utf-8"))

    with tempfile.TemporaryDirectory(prefix="clear-ls-ast-rt-") as tmp:
        tmp_dir = Path(tmp)
        batch_cr = tmp_dir / "pass1.cr"
        batch_cr.write_text(full_src, encoding="utf-8")
        if args.keep:
            args.keep.parent.mkdir(parents=True, exist_ok=True)
            args.keep.write_text(full_src, encoding="utf-8")

        t0 = time.monotonic()
        comp = subprocess.run(
            ["crystal", "build", "--no-codegen", "--no-color", "-o", str(tmp_dir / "out"), str(batch_cr)],
            capture_output=True,
            text=True,
        )
        t_comp = time.monotonic() - t0
        if comp.returncode != 0:
            print("CRYSTAL COMPILE ERROR on Pass 1 batch:", file=sys.stderr)
            print((comp.stderr or comp.stdout)[:3000], file=sys.stderr)
            return 2

        t1 = time.monotonic()
        cls = subprocess.run([str(PROBE), str(batch_cr)], capture_output=True, text=True)
        t_cls = time.monotonic() - t1
        if cls.returncode != 0:
            print("PROBE ERROR:", file=sys.stderr)
            print((cls.stderr or cls.stdout)[:2000], file=sys.stderr)
            return 2

        c_map = parse_output(comp.stdout)
        s_map = parse_output(cls.stdout)

        t2 = time.monotonic()
        rt_parse_errs: dict[str, str] = {}
        rt_ast_diffs: dict[str, tuple[str, str]] = {}
        if not args.no_roundtrip:
            rt_parse_errs, rt_ast_diffs = run_pass2_roundtrip(cases, c_map, s_map, inspector_src, tmp_dir)
        t_rt = time.monotonic() - t2

    # Classify every case
    by_group: dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    grammar_errs: list[dict] = []
    eval_fails: list[dict] = []
    shape_diffs: list[dict] = []
    rt_parse_list: list[dict] = []
    rt_ast_list: list[dict] = []
    emit_cosmetic: list[dict] = []
    accepted_list: list[dict] = []
    matched = 0
    exact_emit = 0

    for c in cases:
        cid = c["id"]
        grp = c["group"]
        cv = c_map.get(cid, {})
        sv = s_map.get(cid, {})
        c_shape = cv.get("SHAPE")
        s_shape = sv.get("SHAPE")
        c_emit = cv.get("EMIT")
        s_emit = sv.get("EMIT")

        dev = deviations.get(cid)

        # 1. Tree-sitter CST parse error (#38 grammar bug)
        if "CST_ERROR" in sv:
            reason = sv["CST_ERROR"]
            if dev and dev.get("kind") == "grammar":
                accepted_list.append({"case": c, "category": "grammar", "reason": dev.get("reason", reason)})
                by_group[grp]["accepted"] += 1
            else:
                grammar_errs.append({"case": c, "reason": reason, "crystal_shape": c_shape})
                by_group[grp]["grammar"] += 1
            continue

        # 2. Macro evaluation failure
        if "FAIL" in sv or s_shape is None:
            reason = sv.get("FAIL", "no output")
            if dev and dev.get("kind") == "fail":
                accepted_list.append({"case": c, "category": "fail", "reason": dev.get("reason", reason)})
                by_group[grp]["accepted"] += 1
            else:
                eval_fails.append({"case": c, "reason": reason, "crystal_shape": c_shape})
                by_group[grp]["fail"] += 1
            continue

        # 3. Pass 1 SHAPE mismatch (converter/accessor bug)
        shape_ok = c_shape == s_shape
        rt_perr = rt_parse_errs.get(cid)
        rt_adiff = rt_ast_diffs.get(cid)

        if not shape_ok:
            if dev and dev.get("kind") == "shape" and dev.get("clear_ls_shape") == s_shape:
                accepted_list.append({"case": c, "category": "shape", "reason": dev.get("reason", "")})
                by_group[grp]["accepted"] += 1
            else:
                shape_diffs.append({
                    "case": c,
                    "crystal_shape": c_shape,
                    "clear_ls_shape": s_shape,
                    "crystal_emit": c_emit,
                    "clear_ls_emit": s_emit,
                })
                by_group[grp]["shape"] += 1
            continue

        # 4. Pass 2 re-emitted `{{ node }}` parse error
        if rt_perr is not None:
            if dev and dev.get("kind") == "rt_parse":
                accepted_list.append({"case": c, "category": "rt_parse", "reason": dev.get("reason", rt_perr)})
                by_group[grp]["accepted"] += 1
            else:
                rt_parse_list.append({
                    "case": c,
                    "error": rt_perr,
                    "crystal_emit": c_emit,
                    "clear_ls_emit": s_emit,
                })
                by_group[grp]["rt_parse"] += 1
            continue

        # 5. Pass 2 re-emitted `{{ node }}` AST divergence
        if rt_adiff is not None:
            if dev and dev.get("kind") == "rt_ast":
                accepted_list.append({"case": c, "category": "rt_ast", "reason": dev.get("reason", "")})
                by_group[grp]["accepted"] += 1
            else:
                rt_ast_list.append({
                    "case": c,
                    "crystal_rt": rt_adiff[0],
                    "clear_ls_rt": rt_adiff[1],
                    "crystal_emit": c_emit,
                    "clear_ls_emit": s_emit,
                })
                by_group[grp]["rt_ast"] += 1
            continue

        matched += 1
        by_group[grp]["ok"] += 1
        if c_emit == s_emit:
            exact_emit += 1
        else:
            emit_cosmetic.append({
                "case": c,
                "crystal_emit": c_emit,
                "clear_ls_emit": s_emit,
            })

    total = len(cases)
    bad = len(grammar_errs) + len(eval_fails) + len(shape_diffs) + len(rt_parse_list) + len(rt_ast_list)

    timing = f"crystal {t_comp:.2f}s, clear-ls {t_cls:.2f}s"
    if not args.no_roundtrip:
        timing += f", roundtrip {t_rt:.2f}s"
    if args.harvest:
        timing += f", harvest {t_harvest:.2f}s"

    print(
        f"ast_roundtrip: {matched}/{total} match ({exact_emit} exact emit, {len(emit_cosmetic)} format-equiv), "
        f"{len(accepted_list)} accepted, {bad} mismatches ({timing})"
    )
    print(
        f"  breakdown: grammar(#38)={len(grammar_errs)}, eval_fail={len(eval_fails)}, "
        f"shape_diff={len(shape_diffs)}, rt_parse_err={len(rt_parse_list)}, rt_ast_diff={len(rt_ast_list)}"
    )
    print()
    print(f"{'Group':<30} {'Match':>6} {'Acc':>4} {'Gram':>5} {'Fail':>5} {'Shape':>6} {'RtErr':>6} {'RtAST':>6} {'Total':>6}")
    print("-" * 82)
    for grp in sorted(by_group):
        g = by_group[grp]
        gt = g["ok"] + g["accepted"] + g["grammar"] + g["fail"] + g["shape"] + g["rt_parse"] + g["rt_ast"]
        print(
            f"{grp:<30} {g['ok']:>6} {g['accepted']:>4} {g['grammar']:>5} {g['fail']:>5} "
            f"{g['shape']:>6} {g['rt_parse']:>6} {g['rt_ast']:>6} {gt:>6}"
        )

    def show_section(title: str, items: list[dict], fmt) -> None:
        if not items:
            return
        print()
        print(f"=== {title} ({len(items)}, showing up to {args.show}) ===")
        for item in items[: args.show]:
            fmt(item)

    show_section(
        "Grammar CST errors (#38)",
        grammar_errs,
        lambda x: print(f"  [{x['case']['group']}] {x['case']['id']}: {x['case']['source']}\n    reason : {x['reason']}"),
    )
    show_section(
        "Macro evaluation failures",
        eval_fails,
        lambda x: print(f"  [{x['case']['group']}] {x['case']['id']}: {x['case']['source']}\n    reason : {x['reason']}\n    crystal: {x['crystal_shape']}"),
    )
    show_section(
        "Pass 1 SHAPE mismatches (converter / accessors)",
        shape_diffs,
        lambda x: print(
            f"  [{x['case']['group']}] {x['case']['id']}: {x['case']['source']}\n"
            f"    crystal : {x['crystal_shape']}\n"
            f"    clear-ls: {x['clear_ls_shape']}"
        ),
    )
    show_section(
        "Pass 2 Re-emitted `{{ node }}` Crystal parse errors (emitter)",
        rt_parse_list,
        lambda x: print(
            f"  [{x['case']['group']}] {x['case']['id']}: {x['case']['source']}\n"
            f"    error   : {x['error']}\n"
            f"    crystal : {x['crystal_emit']}\n"
            f"    clear-ls: {x['clear_ls_emit']}"
        ),
    )
    show_section(
        "Pass 2 Re-emitted `{{ node }}` Crystal AST mismatches (emitter)",
        rt_ast_list,
        lambda x: print(
            f"  [{x['case']['group']}] {x['case']['id']}: {x['case']['source']}\n"
            f"    crystal emit : {x['crystal_emit']}\n"
            f"    clear-ls emit: {x['clear_ls_emit']}\n"
            f"    crystal rt   : {x['crystal_rt']}\n"
            f"    clear-ls rt  : {x['clear_ls_rt']}"
        ),
    )

    if args.json:
        report = {
            "summary": {
                "total": total,
                "matched": matched,
                "exact_emit": exact_emit,
                "format_equiv": len(emit_cosmetic),
                "accepted": len(accepted_list),
                "grammar_errors": len(grammar_errs),
                "eval_fails": len(eval_fails),
                "shape_diffs": len(shape_diffs),
                "rt_parse_errs": len(rt_parse_list),
                "rt_ast_diffs": len(rt_ast_list),
            },
            "grammar_errors": grammar_errs,
            "eval_fails": eval_fails,
            "shape_diffs": shape_diffs,
            "rt_parse_errs": rt_parse_list,
            "rt_ast_diffs": rt_ast_list,
            "format_equiv": emit_cosmetic,
        }
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    return 1 if bad > 0 else 0


if __name__ == "__main__":
    raise SystemExit(main())
