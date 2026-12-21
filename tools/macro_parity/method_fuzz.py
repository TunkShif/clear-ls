#!/usr/bin/env python3
"""Batched combinatorial differential fuzzer for pure macro methods.

    tools/macro_parity/method_fuzz.py [options]

Generates a single Crystal file packing hundreds of pure macro method checks
across (receiver_kind x method x arg_variants x edge_cases), runs
`crystal build --no-codegen` once (~1-2 s) and `bin/probes/macro_eval_batch`
once (<0.2 s), and diffs every case's `(class_name, formatted_value)`.

Needs `make bin/probes/macro_eval_batch`.

Options:
  --only GROUP,...    Filter to specific groups (e.g. number,string,array)
  --seed N            PRNG seed for extra randomized chained expressions
  --random K          Number of extra randomized chains to generate (default 0)
  --deviations PATH   JSON map of accepted case_id -> expected clear-ls value
  --show N            Max mismatches to print (default 60)
  --keep PATH         Write the generated .cr batch file to PATH for debugging
"""

from __future__ import annotations

import argparse
import collections
import json
import os
import random
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PROBE = ROOT / "bin/probes/macro_eval_batch"
DEFAULT_DEVIATIONS = ROOT / "tools/macro_parity/method_fuzz_deviations.json"


def build_cases(only: set[str] | None, seed: int, random_k: int) -> list[tuple[str, str, str]]:
    """Returns list of (group, case_id, crystal_macro_expr)."""
    cases: list[tuple[str, str, str]] = []
    seen_ids: set[str] = set()

    def add(group: str, cid: str, expr: str) -> None:
        if only and group not in only:
            return
        safe_cid = "".join(c if c.isalnum() or c in "_-?:+*/<>=" else "_" for c in cid)
        if safe_cid in seen_ids:
            n = 2
            while f"{safe_cid}_{n}" in seen_ids:
                n += 1
            safe_cid = f"{safe_cid}_{n}"
        seen_ids.add(safe_cid)
        cases.append((group, safe_cid, expr))

    # ------------------------------------------------------------------
    # 1. NumberLiteral
    # ------------------------------------------------------------------
    g = "number"
    nums = ["0", "1", "-5", "7", "42_i64", "1_u16", "0xff", "0b1010", "3.5", "-2.5", "0.0"]
    for i, a in enumerate(nums):
        add(g, f"num_zero_{i}", f"({a}).zero?")
        add(g, f"num_kind_{i}", f"({a}).kind")
        add(g, f"num_to_number_{i}", f"({a}).to_number")
        add(g, f"num_uplus_{i}", f"({a}).+")
        if not a.endswith("u16"):
            add(g, f"num_uminus_{i}", f"({a}).-")
    for i, a in enumerate(["0", "1", "-5", "7", "42_i64", "0xff"]):
        add(g, f"num_bitnot_{i}", f"({a}).~")
    for i, a in enumerate(["65", "97", "48", "0x2603"]):
        add(g, f"num_chr_{i}", f"({a}).chr")

    bin_pairs = [
        ("7", "2"),
        ("-7", "2"),
        ("7", "-2"),
        ("-7", "-2"),
        ("7.0", "2.0"),
        ("7", "2.0"),
        ("7.5", "2"),
        ("0", "5"),
        ("2", "10"),
    ]
    for idx, (a, b) in enumerate(bin_pairs):
        for op in ["+", "-", "*", "/", "//", "<=>", "<", "<=", ">", ">="]:
            add(g, f"num_bin_{idx}_{op}", f"({a}) {op} ({b})")
    for idx, (a, b) in enumerate([("2", "10"), ("3", "0"), ("2.0", "3.0")]):
        add(g, f"num_pow_{idx}", f"({a}) ** ({b})")
    for idx, (a, b) in enumerate([("7", "2"), ("-7", "2"), ("7", "-2"), ("0xff", "0x0f"), ("1", "4"), ("16", "2")]):
        for op in ["%", "&", "|", "^", "<<", ">>"]:
            add(g, f"num_int_{idx}_{op}", f"({a}) {op} ({b})")

    # ------------------------------------------------------------------
    # 2. StringLiteral / SymbolLiteral / MacroId
    # ------------------------------------------------------------------
    g = "string"
    str_samples = [
        '""',
        '"hello"',
        '"Hello World"',
        '"foo_bar_baz"',
        '"FooBarBaz"',
        '"HTTPServer"',
        '"  padded  \\n"',
        '"a::b::c"',
        '"café"',
        '"a,b,,c"',
        '"foo_123_bar"',
    ]
    for i, s in enumerate(str_samples):
        for m in [
            "size",
            "bytesize",
            "empty?",
            "upcase",
            "downcase",
            "capitalize",
            "titleize",
            "camelcase",
            "camelcase(lower: true)",
            "camelcase(lower: false)",
            "underscore",
            "identify",
            "strip",
            "chomp",
            "chars",
            "lines",
            "split",
            "id",
            "stringify",
            "symbolize",
            "class_name",
        ]:
            add(g, f"str_{i}_{m}", f"({s}).{m}")

    # String binary/arg operations
    add(g, "str_add_str", '"foo" + "bar"')
    add(g, "str_add_char", '"foo" + \'!\'')
    add(g, "str_mul_3", '"ab" * 3')
    add(g, "str_mul_0", '"ab" * 0')
    add(g, "str_lt", '"abc" < "abd"')
    add(g, "str_gt", '"abd" > "abc"')
    add(g, "str_cmp_eq", '"abc" == "abc"')
    add(g, "str_starts_str", '"hello".starts_with?("he")')
    add(g, "str_starts_char", '"hello".starts_with?(\'h\')')
    add(g, "str_ends_str", '"hello".ends_with?("lo")')
    add(g, "str_ends_char", '"hello".ends_with?(\'o\')')
    add(g, "str_includes_str", '"hello".includes?("ell")')
    add(g, "str_includes_char", '"hello".includes?(\'e\')')
    add(g, "str_includes_no", '"hello".includes?("xyz")')
    add(g, "str_count_char", '"banana".count(\'a\')')
    add(g, "str_tr", '"hello".tr("el", "ip")')
    add(g, "str_tr_range", '"abc123".tr("a-z", "A-Z")')
    add(g, "str_split_str", '"a::b::c".split("::")')
    add(g, "str_split_char", '"a,b,c".split(\',\')')
    add(g, "str_split_regex", '"a1b22c".split(/\\d+/)')
    add(g, "str_split_empty", '"abc".split("")')
    add(g, "str_gsub_re", '"foo_123_bar".gsub(/([a-z]+)_(\\d+)/, "\\\\2-\\\\1")')
    add(g, "str_gsub_re_0", '"abc".gsub(/b/, "[\\\\0]")')
    add(g, "str_gsub_re_flags", '"AbC".gsub(/a/i, "X")')
    add(g, "str_gsub_block", '"a1b2".gsub(/([a-z])(\\d)/) { |m, g| g[2] + g[1].upcase }')
    add(g, "str_match_op_yes", '"hello123" =~ /\\d+/')
    add(g, "str_match_op_no", '"hello" =~ /\\d+/')
    add(g, "str_to_i_dec", '"42".to_i')
    add(g, "str_to_i_neg", '"-17".to_i')
    add(g, "str_to_i_hex", '"ff".to_i(16)')
    add(g, "str_slice_incl", '"abcdef"[1..3]')
    add(g, "str_slice_excl", '"abcdef"[1...3]')
    add(g, "str_slice_neg", '"abcdef"[-3..-1]')
    add(g, "str_slice_neg_excl", '"abcdef"[1...-1]')
    add(g, "str_slice_open_end", '"abcdef"[2..]')
    add(g, "str_slice_open_beg", '"abcdef"[..2]')
    add(g, "str_slice_utf8", '"héllo"[1..3]')
    add(g, "str_chomp_rn", '"hi\\r\\n".chomp')

    # SymbolLiteral & MacroId return-class & string delegation parity
    g = "sym_id"
    for tag, recv in [
        ("sym", ":foo_bar"),
        ("sym_q", ':"foo bar"'),
        ("id", '"foo_bar".id'),
        ("id_const", '"HTTPServer".id'),
    ]:
        for m in [
            "upcase",
            "downcase",
            "capitalize",
            "camelcase",
            "underscore",
            "identify",
            "size",
            "empty?",
            "starts_with?(\"foo\")",
            "ends_with?(\"bar\")",
            "includes?(\"_\")",
            "gsub(/_/, \"-\")",
            "tr(\"_\", \"-\")",
            "split(\"_\")",
            "id",
            "stringify",
            "symbolize",
            "class_name",
        ]:
            add(g, f"{tag}_{m}", f"({recv}).{m}")

    # ------------------------------------------------------------------
    # 3. CharLiteral / BoolLiteral / NilLiteral
    # ------------------------------------------------------------------
    g = "scalar"
    for i, c in enumerate(["'a'", "'Z'", "'\\n'", "'é'"]):
        for m in ["id", "stringify", "symbolize", "class_name", "nil?", "!"]:
            add(g, f"char_{i}_{m}", f"({c}).{m}")
    for tag, v in [("true", "true"), ("false", "false"), ("nil", "nil")]:
        for m in ["id", "stringify", "symbolize", "class_name", "nil?", "!"]:
            add(g, f"lit_{tag}_{m}", f"({v}).{m}")

    # ------------------------------------------------------------------
    # 4. ArrayLiteral & TupleLiteral
    # ------------------------------------------------------------------
    g = "array"
    for kind, empty_lit, sample_lit, str_lit in [
        ("arr", "[] of Int32", "[3, 1, 2, 1]", '["a", "b", "c"]'),
        ("tup", "{1}", "{3, 1, 2, 1}", '{"a", "b", "c"}'),
    ]:
        for m in [
            "size",
            "empty?",
            "first",
            "last",
            "[0]",
            "[-1]",
            "[99]",
            "[1..2]",
            "[1...3]",
            "[-2..-1]",
            "[1, 2]",
            "includes?(2)",
            "includes?(9)",
            "join(\", \")",
            "join(\"-\")",
            "splat",
            "splat(\", \")",
            "sort",
            "uniq",
            "map { |x| x * 2 }",
            "map &.+(1)",
            "map_with_index { |x, i| x + i }",
            "select { |x| x > 1 }",
            "reject { |x| x == 1 }",
            "find { |x| x > 1 }",
            "find { |x| x > 9 }",
            "any? { |x| x == 2 }",
            "all? { |x| x > 0 }",
            "all? { |x| x > 1 }",
            "reduce { |a, b| a + b }",
            "reduce(10) { |a, b| a + b }",
            "sort_by { |x| -x }",
            "class_name",
        ]:
            add(g, f"{kind}_{m}", f"({sample_lit}).{m}")

        add(g, f"{kind}_str_join", f"({str_lit}).join(\", \")")
        add(g, f"{kind}_str_splat", f"({str_lit}).splat")
        add(g, f"{kind}_add", f"({sample_lit}) + [9]")
        add(g, f"{kind}_sub", f"({sample_lit}) - [1]")
        add(g, f"{kind}_mul_2", f"({sample_lit}) * 2")
        add(g, f"{kind}_mul_0", f"({sample_lit}) * 0")

        if kind == "arr":
            add(g, "arr_empty_size", f"({empty_lit}).size")
            add(g, "arr_empty_empty?", f"({empty_lit}).empty?")
            add(g, "arr_empty_first", f"({empty_lit}).first")
            add(g, "arr_empty_last", f"({empty_lit}).last")
            add(g, "arr_empty_splat", f"({empty_lit}).splat")
            add(g, "arr_empty_splat_trail", f'({empty_lit}).splat(", ")')
            add(g, "arr_of", f"({empty_lit}).of")
            add(g, "arr_of_none", "[1, 2].of")
            add(g, "arr_mut_push", "(a = [1]; a << 2; a.push(3); a.unshift(0); a[1] = 9; a)")
            add(g, "arr_mut_clear", "(a = [1, 2]; a.clear; a)")
            add(g, "arr_each_ret", "[1, 2].each { |x| x }")

    # ------------------------------------------------------------------
    # 5. HashLiteral
    # ------------------------------------------------------------------
    g = "hash"
    h = '{:a => 1, "b" => 2, 3 => :c}'
    for m in [
        "size",
        "empty?",
        "keys",
        "values",
        "to_a",
        "[:a]",
        '["a"]',
        '["b"]',
        "[:b]",
        "[3]",
        "[:missing]",
        "has_key?(:a)",
        'has_key?("a")',
        'has_key?("b")',
        "has_key?(:missing)",
        "map { |k, v| v }",
        "each { |k, v| v }",
        "class_name",
    ]:
        add(g, f"hash_{m}", f"({h}).{m}")
    add(g, "hash_empty_of_k", "({} of String => Int32).of_key")
    add(g, "hash_empty_of_v", "({} of String => Int32).of_value")
    add(g, "hash_mut", '(h = {:a => 1}; h[:b] = 2; h[:a] = 9; h)')
    add(g, "hash_clear", "(h = {:a => 1}; h.clear; h)")

    # ------------------------------------------------------------------
    # 6. NamedTupleLiteral
    # ------------------------------------------------------------------
    g = "ntuple"
    nt = '{a: 1, "b": "two", "c d": 3}'
    for m in [
        "size",
        "empty?",
        "keys",
        "values",
        "to_a",
        "[:a]",
        '["a"]',
        '["a".id]',
        "[:b]",
        '["b"]',
        '["c d"]',
        "[:missing]",
        "has_key?(:a)",
        'has_key?("a")',
        'has_key?("a".id)',
        'has_key?("c d")',
        "has_key?(:missing)",
        "double_splat",
        'double_splat(", ")',
        "map { |k, v| k }",
        "each { |k, v| v }",
        "class_name",
    ]:
        add(g, f"nt_{m}", f"({nt}).{m}")
    add(g, "nt_mut", '(n = {a: 1}; n[:b] = 2; n["a"] = 9; n)')
    add(g, "nt_kw_dsplat", '{if: 1, end: 2}.double_splat')

    # ------------------------------------------------------------------
    # 7. RangeLiteral
    # ------------------------------------------------------------------
    g = "range"
    for tag, r in [
        ("int_incl", "1..4"),
        ("int_excl", "1...4"),
        ("int_empty", "4..1"),
        ("int_same_excl", "2...2"),
        ("char_incl", "'a'..'d'"),
        ("char_excl", "'a'...'d'"),
    ]:
        for m in [
            "begin",
            "end",
            "excludes_end?",
            "to_a",
            "map { |x| x }",
            "class_name",
        ]:
            add(g, f"rng_{tag}_{m}", f"({r}).{m}")
    add(g, "rng_each_ret", "(1..2).each { |x| x }")

    # ------------------------------------------------------------------
    # 8. RegexLiteral / String =~ Regex
    # ------------------------------------------------------------------
    g = "regex"
    add(g, "re_match_str_y", '"foo42" =~ /foo\\d+/')
    add(g, "re_match_str_n", '"bar" =~ /foo\\d+/')
    add(g, "re_match_id_y", '"foo".id =~ /^foo$/')
    add(g, "re_match_ci", '"FOO" =~ /foo/i')
    add(g, "re_match_ml", '"a\\nb" =~ /^b/m')
    add(g, "re_class", "/foo/.class_name")

    # ------------------------------------------------------------------
    # 9. Cross-type equality, is_a?, compare_versions
    # ------------------------------------------------------------------
    g = "eq_isa"
    eq_vals = [
        ("i1", "1"),
        ("f1", "1.0"),
        ("sa", '"a"'),
        ("syma", ":a"),
        ("ida", '"a".id'),
        ("t", "true"),
        ("f", "false"),
        ("n", "nil"),
        ("arr", "[1]"),
        ("tup", "{1}"),
    ]
    for i, (t1, v1) in enumerate(eq_vals):
        for j, (t2, v2) in enumerate(eq_vals):
            if i <= j:
                add(g, f"eq_{t1}_{t2}", f"({v1}) == ({v2})")
                add(g, f"neq_{t1}_{t2}", f"({v1}) != ({v2})")

    for tag, v in [("i", "1"), ("s", '"a"'), ("sym", ":a"), ("id", '"a".id'), ("n", "nil"), ("arr", "[1]")]:
        for ty in [
            "ASTNode",
            "NumberLiteral",
            "StringLiteral",
            "SymbolLiteral",
            "MacroId",
            "NilLiteral",
            "ArrayLiteral",
            "NoReturn",
            "StringLiteral | SymbolLiteral",
            "NumberLiteral | NilLiteral",
        ]:
            add(g, f"isa_{tag}_{ty}", f"({v}).is_a?({ty})")

    for i, (va, vb) in enumerate([
        ("1.2.3", "1.2.3"),
        ("1.2.3", "1.2.4"),
        ("1.10.0", "1.2.0"),
        ("2.0.0-alpha.1", "2.0.0"),
    ]):
        add(g, f"cmpver_{i}", f'compare_versions("{va}", "{vb}")')

    # ------------------------------------------------------------------
    # 10. Optional randomized pure expression chains
    # ------------------------------------------------------------------
    if random_k > 0 and (not only or "random" in only):
        rng = random.Random(seed)
        str_pool = ['"hello_world"', '"FooBar"', '"a_b_c"', '"  xy  "', '"123"']
        str_ops = [
            ".upcase",
            ".downcase",
            ".capitalize",
            ".camelcase",
            ".underscore",
            ".strip",
            ".chomp",
            '.tr("a-z", "A-Z")',
            '.gsub(/[aeiou]/i, "_")',
        ]
        arr_ops = [
            ".uniq",
            ".sort",
            ".map { |x| x + 1 }",
            ".select { |x| x > 0 }",
            ".reject { |x| x > 5 }",
        ]
        for k in range(random_k):
            if k % 2 == 0:
                expr = rng.choice(str_pool)
                for _ in range(rng.randint(1, 3)):
                    expr = f"({expr}){rng.choice(str_ops)}"
                if rng.random() < 0.3:
                    expr = f"({expr}).id"
                elif rng.random() < 0.3:
                    expr = f"({expr}).symbolize"
            else:
                elems = [str(rng.randint(-3, 7)) for _ in range(rng.randint(1, 5))]
                expr = "[" + ", ".join(elems) + "]"
                for _ in range(rng.randint(1, 3)):
                    expr = f"({expr}){rng.choice(arr_ops)}"
                if rng.random() < 0.4:
                    expr = f'({expr}).join(",")'
            add("random", f"rand_{seed}_{k}", expr)

    return cases


def emit_crystal_batch(cases: list[tuple[str, str, str]]) -> str:
    lines = ["# Generated by tools/macro_parity/method_fuzz.py"]
    for _group, cid, expr in cases:
        # Use JSON-encoded case_id so tabs/quotes never break TSV parsing.
        lines.append(f"# CASE:{cid}")
        lines.append(
            f'{{% __v = ({expr}); puts "@CASE\\t{cid}\\t#{{__v.class_name.id}}\\t#{{__v.stringify}}" %}}'
        )
    return "\n".join(lines) + "\n"


def parse_output(text: str) -> dict[str, tuple[str, str]]:
    out: dict[str, tuple[str, str]] = {}
    for line in text.splitlines():
        if not line.startswith("@CASE\t"):
            continue
        parts = line.split("\t", 3)
        if len(parts) == 4:
            _, cid, kind, val = parts
            out[cid] = (kind, val)
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--only", help="Comma-separated groups to run")
    ap.add_argument("--seed", type=int, default=42, help="Seed for --random chains")
    ap.add_argument("--random", type=int, default=0, help="Extra randomized chain cases")
    ap.add_argument("--deviations", type=Path, default=DEFAULT_DEVIATIONS, help="Accepted deviations JSON")
    ap.add_argument("--show", type=int, default=60, help="Max mismatches to print")
    ap.add_argument("--keep", type=Path, help="Save generated .cr batch file to PATH")
    args = ap.parse_args()

    if not PROBE.is_file():
        sys.exit(f"missing {PROBE}; run `make bin/probes/macro_eval_batch` first")

    only = set(args.only.split(",")) if args.only else None
    cases = build_cases(only, args.seed, args.random)
    src = emit_crystal_batch(cases)

    deviations: dict[str, dict] = {}
    if args.deviations and args.deviations.is_file():
        deviations = json.loads(args.deviations.read_text(encoding="utf-8"))

    with tempfile.TemporaryDirectory(prefix="clear-ls-method-fuzz-") as tmp:
        batch_cr = Path(tmp) / "batch.cr"
        batch_cr.write_text(src, encoding="utf-8")
        if args.keep:
            args.keep.parent.mkdir(parents=True, exist_ok=True)
            args.keep.write_text(src, encoding="utf-8")

        t0 = time.monotonic()
        comp = subprocess.run(
            ["crystal", "build", "--no-codegen", "--no-color", "-o", str(Path(tmp) / "out"), str(batch_cr)],
            capture_output=True,
            text=True,
        )
        t_comp = time.monotonic() - t0
        if comp.returncode != 0:
            print("CRYSTAL COMPILE ERROR on generated batch:", file=sys.stderr)
            print(comp.stderr or comp.stdout, file=sys.stderr)
            return 2

        t1 = time.monotonic()
        cls = subprocess.run([str(PROBE), str(batch_cr)], capture_output=True, text=True)
        t_cls = time.monotonic() - t1
        if cls.returncode != 0:
            print("PROBE ERROR:", file=sys.stderr)
            print(cls.stderr or cls.stdout, file=sys.stderr)
            return 2

    c_map = parse_output(comp.stdout)
    s_map = parse_output(cls.stdout)

    matched = 0
    accepted = 0
    mismatches: list[tuple[str, str, str, tuple[str, str] | None, tuple[str, str] | None]] = []
    by_group = collections.defaultdict(lambda: collections.Counter())

    for group, cid, expr in cases:
        cv = c_map.get(cid)
        sv = s_map.get(cid)
        if cv is not None and cv == sv:
            matched += 1
            by_group[group]["ok"] += 1
        elif cid in deviations and sv == (deviations[cid]["class"], deviations[cid]["value"]):
            accepted += 1
            by_group[group]["accepted"] += 1
        else:
            by_group[group]["bad"] += 1
            mismatches.append((group, cid, expr, cv, sv))

    total = len(cases)
    print(
        f"method_fuzz: {matched}/{total} match, {accepted} accepted, "
        f"{len(mismatches)} mismatches "
        f"(crystal {t_comp:.2f}s, clear-ls {t_cls:.2f}s)"
    )
    print()
    print(f"{'Group':<12} {'Match':>6} {'Acc':>5} {'Bad':>5} {'Total':>6}")
    print("-" * 38)
    for grp in sorted(by_group):
        c = by_group[grp]
        gt = c["ok"] + c["accepted"] + c["bad"]
        print(f"{grp:<12} {c['ok']:>6} {c['accepted']:>5} {c['bad']:>5} {gt:>6}")

    if mismatches:
        print()
        print(f"Mismatches (showing up to {args.show} of {len(mismatches)}):")
        for group, cid, expr, cv, sv in mismatches[: args.show]:
            print(f"  [{group}] {cid}: {expr}")
            print(f"    crystal : {cv}")
            print(f"    clear-ls: {sv}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
