# Macro evaluator vs compiler

Results of issue #25 stage 4: the clear-ls macro evaluator compared
with the Crystal compiler on real code. Run on 2026-11-25, Crystal
1.22.2, clear-ls `dev/next` at `a614ea9` plus the changes committed
with this file.

## What is compared

The input is every macro call in value position that the macro survey
finds (issue #25 §4, `tools/macro_survey/`): 2,380 calls in the stdlib,
the compiler and 27 pinned shards. For each call:

- **Expansion**: the clear-ls evaluator's text (`bin/probes/macro_sites`)
  vs the compiler's first-level expansion of the same call. The compiler
  side is `tools/macro_diff/compiler_sites.cr`, a program linked with the
  compiler. Both texts are parsed and printed by the compiler's parser,
  and `__temp_N` names are renumbered, so layout and comments do not
  count.
- **Type**: the type clear-ls infers for the call vs the compiler's type
  of the call. When the enclosing def has several instantiations, the
  compiler gives one type for each.

The compiler only types code that a program reaches. Each call belongs
to one program: the compiler itself (stdlib and compiler calls, Linux
flags), or the specs of its shard (`spec/**/*_spec.cr`).

## How to run it again

```sh
tools/macro_survey/fetch.sh && tools/macro_survey/run.sh
tools/macro_diff/setup.sh          # shards install per shard, athena-spec
tools/macro_diff/build.sh          # release ~10 min; RELEASE=0 ~1 min
make bin/probes/macro_sites
tools/macro_diff/run.py            # ~5 min; writes tools/macro_diff/out/report.txt
```

`run.py --only PROGRAM` runs one program again. The report still
includes the earlier results of the other programs.

### Notes on the harness

- The compiler's cleanup pass replaces each expanded macro call with
  its expansion. It runs even with `no_cleanup` on some paths (code from
  `macro finished` hooks), and it goes into the def bodies those paths
  reach. The driver turns cleanup off, because it runs after typing and
  does not change types. Before this change, 900 of the 951 stdlib and
  compiler calls were missing.
- The compiler side reads the macro's output text from the parser's
  `VirtualFile`, not from the expanded node. The node has already been
  through the normalizer (`unless` became `if`, and `Nop` prints as empty
  lines).
- The Athena components come from a monorepo. Their specs need
  `athena-spec`, which `setup.sh` clones into each `lib/`. The specs in
  Athena console's `spec/bundle/` need the DI bundle, so `run.py` leaves
  them out.
- Run `shards install` for one shard at a time. Parallel runs share the
  shards cache and fail (HTTP 403, TLS and ref-lock errors).

## Results

| | calls |
|---|---|
| Value-position calls from the survey | 2,380 |
| Compiler never types the code | 393 (97 of them win32-only) |
| Typed code at the site is not a macro call (the survey's approximate resolution was wrong) | 132 |
| **Compared** | **1,855** |

Of the 1,855 compared calls:

| Expansion | calls |
|---|---|
| same | 1,433 (77%) |
| clear-ls does not resolve the call to the macro | 188 (10%) |
| different | 125 (7%) |
| evaluator fails (fail closed) | 62 (3%) |
| clear-ls output does not parse | 47 (3%) |

| Type | calls |
|---|---|
| same | 1,029 (55%) |
| clear-ls unknown | 806 (43%) |
| different | 12 (1%) |
| same except the compiler's virtual `T+` | 8 |

Same expansion and same type: 995 (54%).

### By program

| program | compared | same expansion | same type |
|---|---|---|---|
| crystal (stdlib + compiler) | 557 | 439 (79%) | 57 (10%) |
| martenframework/marten | 657 | 591 (90%) | 578 (88%) |
| crystal-ameba/ameba | 182 | 18 (10%) | 0 (0%) |
| omarluq/di | 156 | 153 (98%) | 152 (97%) |
| jgaskins/redis | 53 | 5 (9%) | 16 (30%) |
| kemalcr/kemal | 50 | 42 (84%) | 50 (100%) |
| crystal-lang/crystal-db | 49 | 45 (92%) | 38 (78%) |
| crystal-community/msgpack-crystal | 47 | 43 (91%) | 44 (94%) |
| athena (clock, console, DI, serializer) | 81 | 78 (96%) | 77 (95%) |
| others (i18n, sqlite3, radix, backtracer) | 23 | 19 | 17 |

### By tier

| tier | compared | same expansion | same type |
|---|---|---|---|
| T0 | 1,672 | 1,325 (79%) | 922 (55%) |
| T1 | 178 | 108 (61%) | 107 (60%) |
| T3 | 5 | 0 | 0 |

## Findings

Each finding is marked **fixed**, **bug** (reproduced, not fixed),
**gap** (the evaluator does not support it yet, and fails closed), or
**open** (cause not yet known).

1. **Fixed: `TypeExprParser` raised on some named tuple keys.** For
   `NamedTuple(a: Int32, %[k]: String)`, or a later entry with no key,
   `String#[](Regex)` raised `NilAssertionError`. The exception escaped
   `TypeExprParser#run`, which catches only `IndexError`, so in the
   server a request would fail. It now gives unknown
   (`src/clear_ls/types/type_expr.cr`, spec in
   `spec/types/infer_spec.cr`). Found through msgpack's
   `be_a(NamedTuple(..., %[key_with_"quotes"]: String))`.

2. **Bug: a macro with `*args, &block` called without a block does not
   resolve to the macro.** Repro:
   `module Q; macro m6(*deps, &block); {{deps.size}}; end; end;
   a = Q.m6(1, 2)` gives `no-macro`. The same call without `&block` in
   the macro resolves. In Crystal a macro's block parameter is optional.
   Seen in `Di.provide Printable, Square` (2 calls).

3. **Bug: a keyword as a named-argument key.** `m1(as: 3)` parses to
   `ERROR` in the grammar (`identifier "as" ":"`). The evaluator then
   binds the pieces as positional arguments (`deps.size` is 2, the
   compiler gives 0) when it should fail closed. Seen in
   `Di.provide(as: :primary) { ... }`, where the macro then raises
   "block expects 2 argument(s)". This needs a fix in the grammar fork,
   and a guard in the evaluator against `ERROR` nodes among the
   arguments.

4. **Bug: a `private macro` from another file is used.** redis declares
   `test` and `random_key` inside `macro define_test`, and its specs
   call `define_test redis` at the top. Macros that a macro expansion
   declares are out of scope (§6), so clear-ls cannot see these. It
   then resolves `test` to the top-level `private macro test` in
   `spec/json_spec.cr`, which is private to that file. The resulting
   expansion is json_spec's body (`focus: false`, `redis.del`). Correct
   behaviour: no match, and the call stays unknown. 24 calls have a
   different expansion; 22 more are `no-macro`.

5. **Gap: `NamedTupleLiteral#double_splat`** (`**opts` passed on). 56
   calls: Ameba `issue_for` 51, Marten migration DSL 5.

6. **Gap: `ECR.render` output does not parse** (46 Marten calls).
   Related: `ECR.def_to_s` and kemal `render` (24 calls) differ only in
   the path. The compiler passes `ECR.embed` an absolute path, and
   clear-ls passes the path as written (`"./completion.bash"`).

7. **Open: same expansion, unknown type** (422 calls). Most are in the
   compiler's own sources: `interpret_check_args` 302, `pp_option` 38,
   `PointerPairingHeap.null` 11, `Lexer.gen_check_int_fits_in_size` 10.
   A small copy of `pp_option` (a block body in a class) types as
   `Bool`, so the cause is something these files have and the copy does
   not.

8. **Open: Ameba `issue_for` does not resolve to the macro** (112
   calls), and **`SystemError.from_errno`** does not either (49 calls,
   called as `raise ::File::Error.from_errno(...)` in stdlib system
   code).

9. **Open: other different expansions.**
   - `LLVMBuilderHelper.pointer_cast` (18 calls): clear-ls gives
     `bit_cast(@last, cast.pointer)`, the compiler gives `@last`. This
     is probably a branch on the LLVM version; not checked.
   - `with_overridden_setting` (15 calls) and msgpack `it_packs` (4
     calls).

10. **Different types** (12 calls). The expansion is right but
    inference differs:
    - `raise` inside `with_overridden_setting` gives `Exception` (the
      compiler gives the subclass).
    - msgpack `read_type` gives its alias expanded.
    - `be_a(ModelOne)` gives `?` for the type argument.
    - `pointer_cast` gives `NoReturn`.

## Not compared

- **393 calls the compiler never types.** These are win32-only code
  (97), defs that no program instantiates, and `flag?` branches not
  taken. A Windows-target pass (`--cross-compile --target
  x86_64-windows-msvc` flags) could cover the win32 calls.
- **crystal-vips** (3 calls). Its specs do not reach them.
