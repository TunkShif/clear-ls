"""Portable Crystal language & semantics suites (migrated from tools/nvim/)."""
from lsp_suite.assertions import SuiteSession
from lsp_suite.runner import SuiteSpec, register_suite


def _run_macros(s: SuiteSession) -> None:
    f = "src/app.cr"
    s.check_hover("hover active branch label", f, s.pos_of(f, "label", line_1=14), expect_type="String")
    s.check_hover("hover upcase", f, s.pos_of(f, "upcase", line_1=14), expect_type="String")
    s.check_hover("hover LibDemo.abs", f, s.pos_of(f, "abs", line_1=15), expect_type="Int32")
    s.check_definition("def LibDemo.abs", f, s.pos_of(f, "abs", line_1=15), expect_file="src/app.cr", expect_line=2)
    s.check_hover("hover @size", f, s.pos_of(f, "@size", line_1=15), expect_type="Int32")
    s.check_completion("complete label.", f, s.pos_of(f, "label.size", line_1=15, shift=6), expect_includes=["size"])
    s.check_hover("hover inactive branch wide", f, s.pos_of(f, "wide", line_1=11), expect_type="Int32")
    s.check_hover("hover decl-macro name", f, s.pos_of(f, "name", line_1=21), expect_type="String")
    s.check_hover("hover capitalize", f, s.pos_of(f, "capitalize", line_1=22), expect_type="String")
    s.check_hover("hover top-level v", f, s.pos_of(f, "v", line_1=27), expect_type="Int32")
    s.check_hover("hover top-level n", f, s.pos_of(f, "n", line_1=28), expect_type="Int32")
    s.check_highlights("highlight label", f, s.pos_of(f, "label", line_1=14), expect_lines=[14, 15])


def _run_constants(s: SuiteSession) -> None:
    f = "src/app.cr"
    s.check_hover("hover ARGV", f, s.pos_of(f, "ARGV", line_1=6), expect_type="Array(String)")
    s.check_hover("hover STDIN", f, s.pos_of(f, "STDIN", line_1=7), expect_contains=["IO"])
    s.check_hover("hover PROGRAM_NAME", f, s.pos_of(f, "PROGRAM_NAME", line_1=8), expect_type="String")
    s.check_hover("hover ARGC_UNSAFE", f, s.pos_of(f, "ARGC_UNSAFE", line_1=9), expect_type="Int32")
    s.check_hover("hover Crystal::VERSION", f, s.pos_of(f, "VERSION", line_1=10), expect_type="String")
    s.check_hover("hover args", f, s.pos_of(f, "args", line_1=6), expect_type="Array(String)")
    s.check_hover("hover words", f, s.pos_of(f, "words", line_1=11), expect_type="Array(String)")
    s.check_hover("hover box (P1(Int32))", f, s.pos_of(f, "box", line_1=12), expect_type="P1(Int32)")
    s.check_hover("hover sprintf (varargs)", f, s.pos_of(f, "sprintf", line_1=13), expect_type="String")
    s.check_hover("hover sprintf (array)", f, s.pos_of(f, "sprintf", line_1=14), expect_type="String")


def _run_constructors(s: SuiteSession) -> None:
    f = "src/app.cr"
    s.check_hover("hover custom self.new b", f, s.pos_of(f, "b =", line_1=26), expect_type="String")
    s.check_hover("hover A.new", f, s.pos_of(f, "new", line_1=27), expect_type="A")
    s.check_hover("hover property name decl", f, s.pos_of(f, "name", line_1=21), expect_type="String")
    s.check_hover("hover property macro", f, s.pos_of(f, "property", line_1=21), expect_contains=["macro", "property"])
    s.check_hover("hover foo.name", f, s.pos_of(f, "name", line_1=29), expect_type="String")
    s.check_hover("hover Foo.allocate", f, s.pos_of(f, "allocate", line_1=31), expect_type="Foo")
    s.check_hover("hover al = Foo.allocate", f, s.pos_of(f, "al =", line_1=31), expect_type="Foo")
    s.check_hover("hover @made decl", f, s.pos_of(f, "@made", line_1=34), expect_type="A")
    s.check_hover("hover @made use", f, s.pos_of(f, "@made", line_1=37), expect_type="A")

    s.check_inlay_hints("ivar hints on Foo", f, 19, 24, expect_contains=["String", "Bool", "Int32"], expect_min_count=1)
    s.check_signature_help("signatureHelp A.new(", f, (29, 6), expect_contains=["new"], expect_min_sigs=1)
    s.check_completion("completion A.new", f, (29, 4), expect_includes=["new"])


def _run_macrocalls(s: SuiteSession) -> None:
    f = "src/app.cr"
    s.check_hover("hover superclass macro namespace", f, s.pos_of(f, "namespace", line_1=26), expect_contains=["namespace"])
    s.check_hover("hover mixin macro mixed_in", f, s.pos_of(f, "mixed_in", line_1=27), expect_contains=["mixed_in"])
    s.check_hover("hover own macro own", f, s.pos_of(f, "own", line_1=28), expect_contains=["own"])
    s.check_definition("def namespace macro", f, s.pos_of(f, "namespace", line_1=26), expect_file="src/app.cr", expect_line=3)
    s.check_completion("complete h.storage. (Disk narrowing)", f, s.pos_of(f, "h.storage.", line_1=53, shift=10), expect_includes=["capacity"])
    s.check_hover("hover s.radius=", f, s.pos_of(f, "radius = ", line_1=52), expect_contains=["radius"])


def _run_defmacros(s: SuiteSession) -> None:
    f = "src/app.cr"
    s.check_hover("hover u = User.get(1)", f, s.pos_of(f, "u = User", line_1=49), expect_type="User?")
    s.check_hover("hover m = tup.map", f, s.pos_of(f, "m = tup", line_1=51), expect_type="Tuple(String, String)")
    s.check_hover("hover h = nt.to_h", f, s.pos_of(f, "h = nt", line_1=53), expect_type="Hash(Symbol, Int32 | String)")


def _run_recovery(s: SuiteSession) -> None:
    f = "src/app.cr"
    use_line = s.pos_of(f, "def use_block")[0]
    foo_line = s.pos_of(f, 'u.foo = "ok"')[0]
    bar_pos = s.pos_of(f, "def bar", shift=4)
    coll_line = s.pos_of(f, "e = {} of String => Int32")[0]
    a_pos = s.pos_of(f, "a = 1")
    b_pos = s.pos_of(f, "b = 2")

    s.check_inlay_hints("clean hints use_block", f, use_line, use_line + 6, expect_contains=["String"], expect_min_count=1)
    s.check_semantic_tokens("clean semantic tokens", f, expect_min_tokens=15)
    s.check_document_symbols("clean symbols Service & Coll", f, expect_children={"Service": ["foo", "bar"], "Coll": ["m", "n"]})
    s.check_hover("clean hover a", f, a_pos, expect_type="Int32")
    s.check_hover("clean hover b", f, b_pos, expect_type="Int32")
    s.check_hover("clean hover bar", f, bar_pos, expect_type="String")

    # Broken assignment `u.foo =` preserves block inlay hints & semantic tokens.
    s.set_line(f, foo_line, "    u.foo =")
    s.check_inlay_hints("recovery hints after u.foo =", f, use_line, use_line + 6, expect_contains=["String"], expect_min_count=1)
    s.check_semantic_tokens("recovery tokens after u.foo =", f, expect_min_tokens=15)

    # Incomplete collection literals preserve sibling symbols & locals.
    for expr in ("{}", "{} of String =>", "[]"):
        s.set_line(f, coll_line, f"    e = {expr}")
        s.check_document_symbols(f"recovery symbols coll {expr}", f, expect_children={"Coll": ["m", "n"]})
        s.check_hover(f"recovery hover a ({expr})", f, a_pos, expect_type="Int32")
        s.check_hover(f"recovery hover b ({expr})", f, b_pos, expect_type="Int32")

    # Incomplete assignment before `when` preserves next-branch narrowing.
    when_assign_line = s.pos_of(f, 'y = "s"')[0]
    n_pos = s.pos_of(f, "n = x")
    s.set_line(f, when_assign_line, "    y =")
    s.check_hover("recovery hover n in when Int32 after y =", f, n_pos, expect_type="Int32")

    # Incomplete assignment before `rescue` / `ensure` preserves bindings & clauses.
    rescue_assign_line = s.pos_of(f, "val = 1")[0]
    caught_pos = s.pos_of(f, "caught = ex")
    done_pos = s.pos_of(f, "done = 1")
    s.set_line(f, rescue_assign_line, "  val =")
    s.check_hover("recovery hover caught in rescue after val =", f, caught_pos, expect_type="RecoveryError")
    s.check_hover("recovery hover done in ensure after val =", f, done_pos, expect_type="Int32")

    # `|when|` block param and `when.body` dot receiver stay typed.
    s.check_hover("hover bval = when.body", f, s.pos_of(f, "bval = when.body"), expect_type="String")


def _run_typeparams(s: SuiteSession) -> None:
    f = "src/box.cr"
    s.check_highlights("highlights T", f, (0, 13), expect_lines=[1, 2, 4, 7, 11])
    s.check_references("references T", f, (6, 12), expect_lines=[1, 2, 4, 7, 11])
    s.check_prepare_rename("prepareRename T", f, (6, 12), expect_allowed=True, expect_placeholder="T")
    s.check_rename("rename T -> Elem", f, (0, 13), "Elem", expect_min_edits=5)
    s.check_references("references forall U", f, (10, 19), expect_min_count=3)
    s.check_hover("hover n (Holder(Int32)#get)", f, (16, 0), expect_type="Int32")


def _run_metaclass(s: SuiteSession) -> None:
    f = "src/app.cr"
    s.check_definition("def Session single loc", f, (47, 7), expect_file="src/app.cr", expect_line=29, expect_count=1)
    s.check_hover("hover Session", f, (47, 7), expect_contains=["Session"])
    s.check_prepare_rename("prepareRename Session allowed", f, (28, 6), expect_allowed=True, expect_placeholder="Session")

    s.check_hover("hover inherited db_table", f, (29, 2), expect_contains=["db_table"])
    s.check_definition("def inherited db_table", f, (29, 2), expect_file="src/app.cr", expect_line=13)
    s.check_hover("hover res = Session.all", f, (47, 0), expect_type="String")
    s.check_completion("complete Session. has all", f, (47, 14), expect_includes=["all"])

    s.check_hover("hover reg = Registry.lookup", f, (48, 0), expect_type="String")
    s.check_definition("def Registry.lookup", f, (48, 15), expect_file="src/app.cr", expect_line=44)

    s.check_hover("hover class-level @count c", f, (34, 4), expect_type="Int32")
    s.check_hover("hover class-level @@tag t", f, (35, 4), expect_type="String")
    s.check_hover("hover default param lookup", f, (33, 37), expect_type="String")
    s.check_definition("def default param lookup", f, (33, 37), expect_file="src/app.cr", expect_line=44)


def _run_heredocs(s: SuiteSession) -> None:
    f = "src/app.cr"
    s.check_hover("hover SINGLE heredoc hash", f, s.pos_of(f, "SINGLE", line_1=1), expect_type="Hash(String, String)")
    s.check_hover("hover MULTI heredoc hash", f, s.pos_of(f, "MULTI", line_1=8), expect_type="Hash(String, String)")
    s.check_hover("hover ARR heredoc array", f, s.pos_of(f, "ARR", line_1=17), expect_type="Array(String)")
    s.check_hover("hover msg", f, s.pos_of(f, "msg", line_1=29), expect_type="String")
    s.check_hover("hover interpolated count", f, s.pos_of(f, "count.abs", line_1=25), expect_type="Int32")
    s.check_definition("def interpolated count", f, s.pos_of(f, "count.abs", line_1=25), expect_file="src/app.cr", expect_line=23)


register_suite(SuiteSpec("macros", "macros", _run_macros, entry_file="src/app.cr", tags=("portable", "semantics")))
register_suite(SuiteSpec("constants", "constants", _run_constants, entry_file="src/app.cr", tags=("portable", "semantics")))
register_suite(SuiteSpec("constructors", "constructors", _run_constructors, entry_file="src/app.cr", tags=("portable", "semantics")))
register_suite(SuiteSpec("macrocalls", "macrocalls", _run_macrocalls, entry_file="src/app.cr", tags=("portable", "semantics")))
register_suite(SuiteSpec("defmacros", "defmacros", _run_defmacros, entry_file="src/app.cr", tags=("portable", "semantics")))
register_suite(SuiteSpec("recovery", "recovery", _run_recovery, entry_file="src/app.cr", tags=("portable", "semantics")))
register_suite(SuiteSpec("typeparams", "typeparams", _run_typeparams, entry_file="src/box.cr", tags=("portable", "semantics")))
register_suite(SuiteSpec("metaclass", "metaclass", _run_metaclass, entry_file="src/app.cr", tags=("portable", "semantics")))
register_suite(SuiteSpec("heredocs", "heredocs", _run_heredocs, entry_file="src/app.cr", tags=("portable", "semantics")))
