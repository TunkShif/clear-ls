require "./support"

include ClearLS

private def m(body : String) : String
  "macro m()\n#{body}\nend"
end

private def expect_expansion(macro_src : String, call_src : String, expected : String, **opts)
  MacroSpec.normalize(MacroSpec.expand!(macro_src, call_src, **opts)).should eq MacroSpec.normalize(expected)
end

private class LocalHost < Macros::Host
  def local?(name : String) : Bool
    name == "foo"
  end
end

private class FlagHost < Macros::Host
  def flag?(name : String) : Bool?
    name == "x86" ? true : nil
  end
end

private class VersionHost < Macros::Host
  def crystal_version : String?
    "1.2.3"
  end
end

private def expect_failure(macro_src : String, call_src : String, msg : String, **opts) : Macros::Failure
  r = MacroSpec.expand(macro_src, call_src, **opts)
  r.ok?.should be_false
  f = r.failure.not_nil!
  f.message.should contain msg
  f
end

describe "Macros::Expander binding" do
  it "binds positional arguments as unevaluated syntax" do
    expect_expansion "macro m(a, b)\n{{a}} {{b}}\nend", "m(x + 1, foo)", "x + 1 foo"
  end

  it "applies default values" do
    expect_expansion "macro m(a, b = 2)\n{{a}} {{b}}\nend", "m(1)", "1 2"
  end

  it "collects splat arguments into a tuple" do
    expect_expansion "macro m(*xs)\n{{xs}}|{{xs.size}}|{{xs[0]}}\nend", "m(1, 2)", "{1, 2}|2|1"
  end

  it "collects double-splat arguments into a named tuple" do
    expect_expansion "macro m(**opts)\n{{opts}}|{{opts[:a]}}\nend", "m(a: 1, b: 2)", "{a: 1, b: 2}|1"
  end

  it "binds named arguments by external name" do
    expect_expansion "macro m(a, to obj)\n{{obj}}\nend", "m(1, to: @x)", "@x"
  end

  it "binds __LINE__ and __FILE__ from the call site" do
    MacroSpec.expand!("macro m(l = __LINE__, f = __FILE__)\n{{l}}|{{f}}\nend", "\n\nm", file: "foo/bar.cr")
      .should contain "3|"
    MacroSpec.expand!("macro m(l = __LINE__, f = __FILE__)\n{{l}}|{{f}}\nend", "m", file: "foo/bar.cr")
      .should contain %(|"foo/bar.cr")
  end

  it "binds the call block and yields its body" do
    MacroSpec.normalize(MacroSpec.expand!(m("{{yield}}"), "m { x + 1 }")).should eq "begin x + 1 end"
  end

  it "fails on missing positional argument" do
    expect_failure "macro m(a, b)\nend", "m(1)", "wrong number of arguments"
  end

  it "fails on too many positional arguments" do
    expect_failure "macro m(a)\nend", "m(1, 2)", "wrong number of arguments"
  end

  it "fails on unknown named argument" do
    expect_failure "macro m(a)\nend", "m(1, z: 2)", "no parameter named"
  end

  it "rejects a named argument that repeats a positional parameter" do
    expect_failure "macro m(x, **opts)\n{{x}}\nend", "m(1, x: 2)", "already specified"
  end

  it "binds a different named argument into the double splat" do
    expect_expansion "macro m(x, **opts)\n{{x}} {{opts[:y]}}\nend", "m(1, y: 2)", "1 2"
  end

  it "rejects a named argument that targets the splat even with a double splat" do
    src = "macro m(*items, **opts)\n{{items.size}} {{opts[:other]}}\nend"
    expect_failure(src, "m(items: 2)", "targets a splat parameter").in_caller.should be_true
    expect_failure(src, "m(1, items: 2)", "targets a splat parameter").in_caller.should be_true
    expect_expansion(src, "m(1, other: 2)", "1 2")
    expect_expansion("macro m(*, items, **opts)\n{{items}} {{opts[:other]}}\nend", "m(items: 1, other: 2)", "1 2")
  end

  it "marks caller-side failures with in_caller" do
    f = expect_failure "macro m(a, b)\nend", "m(1)", "wrong number of arguments"
    f.in_caller.should be_true
  end

  it "fails closed when call arguments contain parse errors" do
    f1 = expect_failure "macro m(*deps)\n{{deps.size}}\nend", "m(as: 3)", "parse error in call arguments"
    f1.in_caller.should be_true

    f2 = expect_failure "module Di\n  macro provide(*deps, as name = nil, &block)\n{{deps.size}}\n  end\nend",
      "Di.provide(as: :primary) { |x| x }", "parse error in call arguments"
    f2.in_caller.should be_true

    f3 = expect_failure "macro m(*deps)\n{{deps.size}}\nend", "m as: 3", "parse error in call arguments"
    f3.in_caller.should be_true

    f4 = expect_failure "module Di\n  macro [](*args)\n{{args.size}}\n  end\nend", "Di[as: 3]", "parse error in call arguments"
    f4.in_caller.should be_true

    # A parse error isolated inside the block body must not reject valid call arguments.
    expect_expansion "macro m(a, &block)\n{{a}}\nend", "m(1) { if }", "1"
  end

  it "treats identifier args as calls unless host.local? says otherwise" do
    expect_expansion "macro m(a)\n{{a.is_a?(Call)}}|{{a.is_a?(Var)}}\nend", "m(foo)", "true|false"
    MacroSpec.normalize(MacroSpec.expand!("macro m(a)\n{{a.is_a?(Call)}}|{{a.is_a?(Var)}}\nend", "m(foo)", host: LocalHost.new)).should eq "false|true"
  end

  it "binds index-call arguments (receiver, operator and argument_list excluded)" do
    src = "module Di\n  macro [](type, name = nil)\n{{type}}.new({{name}})\n  end\nend"
    MacroSpec.normalize(MacroSpec.expand!(src, "Di[Foo]")).should eq "Foo.new(nil)"
    MacroSpec.normalize(MacroSpec.expand!(src, "Di[Foo, :x]")).should eq "Foo.new(:x)"
    MacroSpec.normalize(MacroSpec.expand!(src, "Di[Foo, name: :x]")).should eq "Foo.new(:x)"
  end

  it "skips comment nodes in call argument lists while preserving ASTNode#doc" do
    rec_src = <<-CR
      macro record(name, *properties)
        {{name.id}}|{{properties.size}}|{% for p in properties %}[{{p.var.id}}:{{p.type}}={{p.doc}}]{% end %}
      end
      CR
    call_src = <<-CR
      record Foo,
        # The user's name.
        name : String,
        # The user's age.
        age : Int32
      CR
    expect_expansion(rec_src, call_src, %{Foo|2|[name:String="The user's name."][age:Int32="The user's age."]})

    # Parenthesized calls and named arguments with comments inside argument_list.
    paren_src = "macro m(a, b)\n{{a}}|{{b}}\nend"
    paren_call = "m(\n  # first arg\n  1,\n  # second arg\n  b: 2\n  # trailing comment\n)"
    expect_expansion(paren_src, paren_call, "1|2")

    # Index calls with comments inside brackets.
    idx_src = "module Di\n  macro [](type, name = nil)\n{{type}}.new({{name}})\n  end\nend"
    idx_call = "Di[\n  # target type\n  Foo,\n  # optional name\n  name: :x\n]"
    MacroSpec.normalize(MacroSpec.expand!(idx_src, idx_call)).should eq "Foo.new(:x)"
  end

  it "supports []= on hashes and arrays in macro code" do
    expect_expansion m("{% h = {:a => 0} %}{% h[:a] = 1 %}{{h[:a]}}"), "m", "1"
    expect_expansion m("{% a = [0] %}{% a[0] = 7 %}{{a[0]}}"), "m", "7"
  end
end

describe "Macros::Expander control constructs" do
  it "evaluates {{ }} expressions with to_s" do
    expect_expansion m(%[{{1 + 2}} {{ "s" }} {{ :sym }} {{ [1, 2] }}]), "m", %[3 "s" :sym [1, 2]]
  end

  it "supports {% if %}/{% elsif %}/{% else %} with truthiness" do
    expect_expansion "macro m()\n{% if false %}a{% elsif nil %}b{% elsif 1 %}c{% else %}d{% end %}\nend", "m", "c"
    expect_expansion "macro m()\n{% x = 1 %}{% x = nil %}{% if x %}a{% else %}b{% end %}\nend", "m", "b"
  end

  it "supports {% unless %}" do
    expect_expansion "macro m()\n{% unless false %}ok{% end %}\nend", "m", "ok"
  end

  it "iterates {% for %} over arrays and tuples" do
    expect_expansion "macro m(*xs)\n{% for x in xs %}[{{x}}]{% end %}\nend", "m(1, 2)", "[1][2]"
  end

  it "iterates {% for %} with two variables over arrays" do
    expect_expansion "macro m(*xs)\n{% for x, i in xs %}[{{i}}:{{x}}]{% end %}\nend", "m(9, 8)", "[0:9][1:8]"
  end

  it "iterates {% for %} with two variables over hashes and named tuples" do
    expect_expansion "macro m(**kw)\n{% for k, v in kw %}[{{k}}={{v}}]{% end %}\nend", "m(a: 1)", "[a=1]"
    expect_expansion m("{% for k, v in {1 => 2} %}[{{k}}={{v}}]{% end %}"), "m", "[1=2]"
  end

  it "iterates {% for %} over ranges" do
    expect_expansion m("{% for i in 1..3 %}{{i}}{% end %}"), "m", "123"
  end

  it "removes loop variables after {% for %}" do
    expect_failure m("{% for x in [1] %}{% end %}{{x}}"), "m", "undefined macro variable or method"
  end

  it "supports {% begin %}" do
    expect_expansion m("{% begin %}ok{% end %}"), "m", "ok"
  end

  it "emits {% verbatim do %} body unchanged" do
    expect_expansion m("{% verbatim do %}{{ x }}{% end %}"), "m", "{{ x }}"
  end

  it "supports assignment to macro variables" do
    expect_expansion m("{% x = 1 %}{% x = x + 1 %}{{x}}"), "m", "2"
  end

  it "evaluates ternary, and/or/not in code" do
    expect_expansion m("{{true ? 1 : 2}} {{true && false}} {{false || true}} {{!false}}"), "m", "1 false true true"
  end

  it "emits escaped \\{{ }} and \\{% %} verbatim" do
    MacroSpec.normalize(MacroSpec.expand!(m("\\{{ x }}"), "m")).should eq "{{ x }}"
    MacroSpec.normalize(MacroSpec.expand!(m("\\{% if true %}x\\{% end %}"), "m")).should eq "{% if true %}x{% end %}"
  end

  it "expands {{ }} nested inside {{ }} interpolation contexts" do
    expect_expansion m(%[{% x = 1 %}foo_{{x}}_bar]), "m", "foo_1_bar"
  end

  it "evaluates %var into fresh names" do
    MacroSpec.normalize(MacroSpec.expand!(m("%a = 1\n%a\n%a"), "m")).should eq "__t0 = 1 __t0 __t0"
    MacroSpec.normalize(MacroSpec.expand!(m("%a = 1\n%b = 2\n%a %b"), "m")).should eq "__t0 = 1 __t1 = 2 __t0 __t1"
  end

  it "keys %var{...} fresh names per key" do
    MacroSpec.normalize(MacroSpec.expand!(m(%[%v{"a"} %v{"b"} %v{"a"}]), "m")).should eq "__t0 __t1 __t0"
  end

  it "string-interpolates nested splices" do
    MacroSpec.normalize(MacroSpec.expand!(m(%[%p = "#{{{ "x" }}} !"]), "m")).should eq %(__t0 = "x !")
  end
end

describe "Macros::Expander methods" do
  it "supports core universal methods" do
    expect_expansion m(%[{{ 1.id }}|{{ 1.stringify }}|{{ 1.is_a?(NumberLiteral) }}|{{ 1 == 1 }}|{{ 1 != 2 }}|{{ nil.nil? }}|{{ !1.nil? }}]),
      "m", "1|\"1\"|true|true|true|true|true"
  end

  it "supports string methods" do
    expect_expansion m(%[{{ "ab".size }}|{{ "ab"[0] }}|{{ "a" + "b" }}|{{ "a-b".split("-") }}|{{ "abc".gsub("b", "x") }}|{{ "aB".upcase }}|{{ "AB".downcase }}|{{ "FooBar".underscore }}|{{ "foo_bar".camelcase }}|{{ "abc".starts_with?("a") }}|{{ "abc".ends_with?("c") }}|{{ " x ".strip }}|{{ "a-b-c".tr("-", "+") }}|{{ "12".to_i }}]),
      "m", %{2|"a"|"ab"|["a", "b"]|"axc"|"AB"|"ab"|"foo_bar"|"FooBar"|true|true|"x"|"a+b+c"|12}
  end

  it "supports number methods" do
    expect_expansion m(%[{{ 3 - 1 }}|{{ 2 * 4 }}|{{ 7 / 2 }}|{{ 7 % 3 }}|{{ 2 ** 3 }}|{{ 1 < 2 }}|{{ 2 <= 2 }}|{{ 3 > 2 }}|{{ 3 >= 4 }}|{{ 1 <=> 2 }}]),
      "m", "2|8|3.5|1|8.0|true|true|true|false|-1"
  end

  it "supports array/tuple methods" do
    expect_expansion m(%[{{ [1, 2].size }}|{{ [1, 2].first }}|{{ [1, 2].last }}|{{ [1, 2].empty? }}|{{ [1, 2].includes?(2) }}|{{ [1, 2, 1].uniq }}|{{ [2, 1].sort }}|{{ [1, 2].join("-") }}|{{ [1, 2].map(&.id) }}|{{ {1, 2}.to_a }}]),
      "m", %{2|1|2|false|true|[1, 2]|[1, 2]|"1-2"|[1, 2]|[1, 2]}
  end

  it "supports hash/named-tuple methods" do
    expect_expansion "macro m(**kw)\n{{kw.keys}}|{{kw.values}}|{{kw.has_key?(:a)}}|{{kw.size}}\nend",
      "m(a: 1)", "[a]|[1]|true|1"
  end

  it "supports NamedTupleLiteral#double_splat and **opts forwarding" do
    macro_src = "macro m(**opts)\nfoo({{opts.double_splat}})\nend"
    expect_expansion macro_src, "m()", "foo()"
    expect_expansion macro_src, "m(a: 1)", "foo(a: 1)"
    expect_expansion macro_src, %(m(a: 1, b: "hi")), %(foo(a: 1, b: "hi"))

    # Optional trailing string: omitted when empty, appended when non-empty.
    trailing_src = %(macro m(**opts)\nfoo({{opts.double_splat(", ")}}x: 0)\nend)
    expect_expansion trailing_src, "m()", "foo(x: 0)"
    expect_expansion trailing_src, "m(a: 1)", "foo(a: 1, x: 0)"
    expect_expansion trailing_src, %(m(a: 1, b: "hi")), %(foo(a: 1, b: "hi", x: 0))

    # Return value is a MacroId.
    expect_expansion "macro m(**opts)\n{{opts.double_splat.is_a?(MacroId)}}|{{opts.double_splat.stringify}}\nend",
      "m(a: 1)", %(true|"a: 1")

    # `**opts` forwarding syntax dispatches to `double_splat`.
    fwd_src = "macro m(**opts)\nfoo({{**opts}})\nend"
    expect_expansion fwd_src, "m()", "foo()"
    expect_expansion fwd_src, "m(a: 1, b: 2)", "foo(a: 1, b: 2)"

    # Quoted keys: non-identifier keys stay quoted, plain identifier keys unquote.
    expect_expansion macro_src, %(m("a-b": 1, "c": 2)), %(foo("a-b": 1, c: 2))
    expect_expansion m(%[{% t = {a: 1} %}{% t["a-b"] = 2 %}foo({{t.double_splat}})]),
      "m", %(foo(a: 1, "a-b": 2))

    # Argument validation: requires 0..1 StringLiteral arg (even when empty).
    expect_failure "macro m(**opts)\n{{opts.double_splat(1)}}\nend", "m()", "must be a StringLiteral"
    expect_failure "macro m(**opts)\n{{opts.double_splat(1)}}\nend", "m(a: 1)", "must be a StringLiteral"
    expect_failure %(macro m(**opts)\n{{opts.double_splat(",", " ")}}\nend), "m(a: 1)", "wrong number of arguments"
  end

  it "omits trailing string on empty ArrayLiteral/TupleLiteral#splat" do
    splat_src = %(macro m(*args, **opts)\nfoo({{args.splat(", ")}}{{opts.double_splat}})\nend)
    expect_expansion splat_src, "m(a: 1)", "foo(a: 1)"
    expect_expansion splat_src, "m(1, 2, a: 3)", "foo(1, 2, a: 3)"
    expect_expansion splat_src, "m(1, 2)", "foo(1, 2, )"
  end

  it "supports symbol and char methods" do
    expect_expansion m(%[{{ :foo.id }}|{{ :foo.stringify }}|{{ 'a'.id }}]), "m", %{foo|":foo"|a}
  end

  it "supports AST node introspection" do
    expect_expansion "macro m(a)\n{{a.class_name}}|{{a.name.stringify}}\nend", "m(foo(1, x: 2))", %[Call|"foo"]
    expect_expansion "macro m(a)\n{{a.receiver.stringify}}|{{a.block_arg.stringify}}\nend", "m(x.y(&.z))", %["x"|"z"]
    expect_expansion "macro m(a)\n{{a.var.id}}|{{a.type}}|{{a.value.stringify}}\nend", "m(x : Int32)", "x|Int32|\"\""
    expect_expansion "macro m(a)\n{{a.target.id}}|{{a.value}}\nend", "m(x = 1)", "x|1"
    expect_expansion "macro m(a)\n{{a.named_args[0].name}}|{{a.named_args[0].value.id}}\nend", "m(foo(x: 1))", "x|1"
  end

  it "supports the is_a? hierarchy" do
    expect_expansion "macro m(a)\n{{a.is_a?(ASTNode)}}|{{a.is_a?(TypeDeclaration)}}|{{a.is_a?(Call)}}|{{a.is_a?(Var)}}\nend",
      "m(x : Int32)", "true|true|false|false"
  end

  it "supports @caller" do
    expect_expansion m("{{@caller.size}}|{{@caller[0].name.id}}"), "m", "1|m"
  end

  it "supports flag? via host" do
    MacroSpec.expand!(m("{{flag?(:x86)}}"), "m", host: FlagHost.new).should contain "true"
  end

  it "supports regex matching and flags" do
    expect_expansion m(%[{{ "abc" =~ /b/ }}|{{ "abc" =~ /d/ }}|{{ "abc" =~ 1 }}|{{ /A/i =~ "a" }}|{{ /x/ === "x" }}|{{ "aB".gsub(/b/i, "x") }}]),
      "m", %{true|false|false|true|true|"ax"}
  end

  it "supports Crystal::VERSION via host" do
    MacroSpec.normalize(MacroSpec.expand!(m("{{::Crystal::VERSION}}|{{Crystal::VERSION}}"), "m", host: VersionHost.new))
      .should eq %("1.2.3"|"1.2.3")
    expect_failure m("{{::Crystal::VERSION}}"), "m", "can't resolve path"
  end

  it "supports compare_versions" do
    expect_expansion m("{{compare_versions(\"1.0.0\", \"1.1.0\") < 0}}|{{compare_versions(::Crystal::VERSION, \"1.0.0\") >= 0}}"),
      "m", "true|true", host: VersionHost.new
    expect_failure m("{{compare_versions(\"x\", \"1.0.0\")}}"), "m", "invalid version"
  end

  it "mutates collections in place" do
    expect_expansion m("{% list = [] of Nil %}{% for x in [1, 2] %}{% list << x %}{% end %}{{ list }}"), "m", "([1, 2] of Nil)"
    expect_expansion m("{% a = [1] %}{% a.push(2) %}{% a.unshift(0) %}{{ a }}"), "m", "[0, 1, 2]"
    expect_expansion m("{% a = [1] %}{% b = a %}{% a << 2 %}{{ b.size }}"), "m", "2"
    expect_expansion m("{% h = {:k => [] of Nil} %}{% h[:k] << 1 %}{{ h[:k].size }}"), "m", "1"
    expect_expansion m("{% h = {:a => 0} %}{% g = h %}{% h[:b] = 1 %}{{ g[:b] }}"), "m", "1"
    expect_expansion m("{% t = {a: 0} %}{% s = t %}{% t[:b] = 2 %}{{ s[:b] }}"), "m", "2"
    expect_expansion m("{% a = [1, 2] %}{{ a[0] = 9 }}|{{ a }}"), "m", "9|[9, 2]"
    expect_expansion m("{% a = [1, 2] %}{% a.clear %}{{ a.size }}"), "m", "0"
    # The compiler shares ArrayLiteral/TupleLiteral mutators (methods.cr
    # interpret_array_or_tuple_method); TupleLiteral#clear is the only one
    # it lacks.
    expect_expansion m("{% t = {1} %}{% t << 2 %}{{ t }}"), "m", "{1, 2}"
    expect_failure m("{% t = {1} %}{% t.clear %}"), "m", "TupleLiteral"
  end

  it "returns new collections for non-mutating methods" do
    expect_expansion m("{% a = [2, 1] %}{% b = a.sort %}{% a << 3 %}{{ b }}|{{ a }}"), "m", "[1, 2]|[2, 1, 3]"
    expect_expansion m("{% a = [1] %}{% b = a + [2] %}{% a << 3 %}{{ b.size }}"), "m", "2"
    expect_expansion m("{% t = {1} %}{% a = t.to_a %}{% a << 2 %}{{ t.size }}"), "m", "1"
  end

  it "keeps the declared `of` type on collection literals" do
    em = ->(body : String) { "macro m(e)\n#{body}\nend" }
    expect_expansion em.call("{{ e }}"), "m([] of Int32)", "([] of Int32)"
    expect_expansion em.call("{{ e }}"), "m([1, 2] of Int32)", "([1, 2] of Int32)"
    expect_expansion em.call("{{ e }}"), "m({} of String => Int32)", "({} of String => Int32)"
    expect_expansion em.call("{{ e }}"), %(m({"a" => 1} of String => Int32)), %(({"a" => 1} of String => Int32))
    expect_expansion m("{% a = [] of Nil %}{{ a }}"), "m", "([] of Nil)"
    expect_expansion m("{% h = {} of String => Int32 %}{{ h }}"), "m", "({} of String => Int32)"
    # `of`/`of_key`/`of_value` (compiler: the `of` node or Nop).
    expect_expansion m("{% a = [] of Int32 %}{{ a.of }}"), "m", "Int32"
    expect_expansion m("{% a = [1] %}{{ a.of }}"), "m", ""
    expect_expansion m("{% h = {} of String => Int32 %}{{ h.of_key }}|{{ h.of_value }}"), "m", "String|Int32"
    # The compiler builds derived collections without `of`
    # (klass.new(elements) in interpret_array_or_tuple_method); in-place
    # mutation keeps it.
    expect_expansion m("{% a = [1, 2] of Int32 %}{{ a + [3] }}"), "m", "[1, 2, 3]"
    expect_expansion m("{% a = [] of Int32 %}{% a << 1 %}{{ a }}"), "m", "([1] of Int32)"
    # `of` participates in equality (compiler def_equals includes it).
    expect_expansion m("{{ [1] == [1] of Int32 }}"), "m", "false"
    expect_expansion m("{% a = [] of Int32 %}{% b = [] of Int32 %}{{ a == b }}"), "m", "true"
    # Emitted typed literals are parenthesised: a trailing `.`/`[` would
    # otherwise continue the `of` type.
    expect_expansion em.call("{{ e }}.size"), "m([] of Int32)", "([] of Int32).size"
    expect_expansion em.call("{{ e }}[0]"), "m([1] of Int32)", "([1] of Int32)[0]"
    expect_expansion em.call("{{ e }} + {{ e }}"), "m([] of Int32)", "([] of Int32) + ([] of Int32)"
  end

  it "evaluates literals fresh each time" do
    expect_expansion m("{% for i in [1, 2] %}{% a = [] of Nil %}{% a << i %}{{ a.size }}{% end %}"), "m", "11"
  end
end

describe "Macros::Expander failures" do
  it "fails on unsupported method" do
    expect_failure m("{{1.frobnicate}}"), "m", "unsupported method"
  end

  it "fails on paths in macro code" do
    expect_failure m("{{Foo}}"), "m", "can't resolve path"
  end

  it "fails on @type without a host" do
    expect_failure m("{{@type}}"), "m", "@type"
  end

  it "fails with the {% raise %} message" do
    r = MacroSpec.expand(m("{% raise \"boom\" %}"), "m")
    r.ok?.should be_false
    r.failure.not_nil!.message.should contain "boom"
  end

  it "fails on step limit" do
    r = MacroSpec.expand(m("{% for i in 1..1000000 %}{{i}}{% end %}"), "m", step_limit: 100)
    r.ok?.should be_false
    r.failure.not_nil!.message.should contain "steps"
  end

  it "fails on unsupported top-level macro methods" do
    expect_failure m("{{env(\"X\")}}"), "m", "unsupported top-level macro method"
    expect_failure m("{{run(\"x\")}}"), "m", "unsupported top-level macro method"
  end

  it "fails on yield with arguments" do
    expect_failure m("{{yield(1)}}"), "m { }", "yield"
  end

  it "fails on unknown identifiers" do
    expect_failure m("{{bogus}}"), "m", "undefined macro variable or method"
  end

  it "turns uncaught exceptions into an internal-error failure" do
    expect_failure m("{{ \"a\".gsub(/(/, \"b\") }}"), "m", "internal error: ArgumentError"
  end

  it "fails on has_attribute?" do
    expect_failure m("{{1.has_attribute?(:x)}}"), "m", "unsupported method"
  end
end

# Fake TypeRef/host for the TypeNode plumbing; the DefMap-backed
# MacroTypeRef is covered in spec/types/macro_call_spec.cr.
private class FakeTypeRef < Macros::TypeRef
  def initialize(@name : String, @subcount = 0)
  end

  def to_s(io : IO) : Nil
    io << @name
  end

  def ==(other : Macros::TypeRef) : Bool
    other.is_a?(FakeTypeRef) && other.@name == @name
  end

  def call(method : String, args : Array(Macros::Value), named : Array(Macros::NamedV),
           block : Macros::CallBlock?, interp : Macros::Interpreter) : Macros::Value?
    case method
    when "name"     then Macros::MacroIdV.new(@name)
    when "subcount" then Macros::NumV.new(@subcount.to_i64)
    else                 nil
    end
  end
end

private class TypeNodeHost < Macros::Host
  def at_type : Macros::Value?
    Macros::TypeNodeV.new(FakeTypeRef.new("main", 2))
  end

  def resolve_path(text : String) : Macros::TypeRef | Syntax::Node | Nil
    case text
    when "Foo" then FakeTypeRef.new("Foo", 2)
    when "Bar" then FakeTypeRef.new("Bar")
    when "N"
      MacroSpec.parse_root("N = 7").named_children
        .find(&.kind.const_assign?).not_nil!.named_child(1)
    end
  end
end

describe "Macros::Expander TypeNode / path resolution" do
  host = TypeNodeHost.new

  it "exposes @type as a TypeNode" do
    src = "macro m
  {{@type.name}} / {{@type.subcount}}
end"
    MacroSpec.expand!(src, "m", host: host).strip.should eq "main / 2"
  end

  it "resolves paths to TypeNodes" do
    src = "macro m
  {{Foo}} == {{Foo}}: {{Foo == Foo}}, {{Foo == Bar}}
end"
    MacroSpec.expand!(src, "m", host: host).strip.should eq "Foo == Foo: true, false"
  end

  it "resolves a constant path to its value node" do
    src = "macro m
  {{N}} + {{N}}
end"
    MacroSpec.expand!(src, "m", host: host).strip.should eq "7 + 7"
  end

  it "supports Path#resolve and #resolve?" do
    src = "macro m(t, u)
  {{t.resolve == Foo}} / {{u.resolve?.nil?}}
end"
    MacroSpec.expand!(src, "m(Foo, Missing)", host: host).strip.should eq "true / true"
  end

  it "TypeNode#resolve is the node itself" do
    src = "macro m
  {{Foo.resolve == Foo}}
end"
    MacroSpec.expand!(src, "m", host: host).strip.should eq "true"
  end

  it "fails on unresolved paths" do
    src = "macro m
  {{Missing}}
end"
    r = MacroSpec.expand(src, "m", host: host)
    r.ok?.should be_false
    r.failure.not_nil!.message.should contain "Missing"
  end

  it "fails on unsupported TypeNode methods" do
    src = "macro m
  {{@type.instance_vars}}
end"
    r = MacroSpec.expand(src, "m", host: host)
    r.ok?.should be_false
    r.failure.not_nil!.message.should contain "unsupported method TypeNode#instance_vars"
  end
end

describe "Macros::Expander MacroId equality" do
  it "compares a MacroId with a string or symbol by text, nothing else" do
    MacroSpec.expand!("macro m\n{{ \"a\".id == \"a\" }} {{ :a.id == :a }} {{ \"a\" == \"a\".id }} {{ [\"a\"].includes?(\"a\".id) }}\nend", "m").strip.should eq "true true false false"
  end
end

describe "Macros::Expander multibyte splices" do
  it "keeps UTF-8 text around {{ }}, interpolation, and %var" do
    x_splice = "{{" + "x}}"
    hash_interp = "\#{" + " {{" + "x}} }"
    src = <<-CR
      macro m
        {% x = "Z" %}
        # 日本語
        #{x_splice}
        # 😀
        %var
        s = "日本語 #{hash_interp}"
        t = "😀 #{hash_interp}"
        u = "日本語 #{x_splice}"
      end
      CR
    text = MacroSpec.expand!(src, "m")
    text.should contain "# 日本語"
    text.should contain "# 😀"
    text.should contain %(s = "日本語 Z")
    text.should contain %(t = "😀 Z")
    # A bare `{{ }}` inside a string prints the value (quotes included).
    text.should contain %(u = "日本語 "Z"")
    text.should contain "__temp_"
    text.should_not contain x_splice

    cjk = "日" * 40
    long_src = <<-CR
      macro m
        {% x = "Z" %}
        s = "#{cjk}#{hash_interp}"
      end
      CR
    long = MacroSpec.expand!(long_src, "m")
    long.should contain %(s = "#{cjk}Z")
  end

  it "does not raise when a trailing backslash follows multibyte content" do
    x_splice = "{{" + "x}}"
    src = "macro m\n{% x = \"Z\" %}\n日本語 \\#{x_splice}\nend\n"
    text = MacroSpec.expand!(src, "m")
    text.should contain "日本語 #{x_splice}"
    text.should_not contain "日本語 \\"
    text.should_not contain "\"Z\""
  end
end

describe "Macros::Expander allocation limits" do
  it "rejects huge string and array growth before allocating" do
    expect_failure(m(%({% s = "a" * 10_000_000 %})), "m", "exceeded")
    expect_failure(m(%({% s = "a".ljust(10_000_000) %})), "m", "exceeded")
    expect_failure(m(%({% s = "a".rjust(10_000_000) %})), "m", "exceeded")
    expect_failure(m(%({% a = [0] * 10_000_000 %})), "m", "exceeded")
    expect_failure(m(%({% s = "a" * -1 %})), "m", "negative")
    expect_failure(m(%({% a = [0] * -1 %})), "m", "negative")
    expect_failure(m(%({% s = "hello" + "world" %})), "m", "exceeded", max_output: 8)
    expect_failure(m(%({% s = "hello" << "world" %})), "m", "exceeded", max_output: 8)
  end

  it "still repeats small strings and arrays" do
    expect_expansion(m(%({{ "a" * 3 }})), "m", %("aaa"))
    expect_expansion(m(%({{ [1] * 2 }})), "m", "[1, 1]")
    expect_expansion(m(%({{ "a".ljust(3) }})), "m", %("a  "))
  end

  it "fails closed on cyclic and deeply nested collections" do
    expect_failure(m("{% a = [1] %}\n{% a << a %}\n{{a}}"), "m", "cyclic")
    expect_failure(m("{% a = [1] %}\n{% a << a %}\n{{ a == a }}"), "m", "cyclic")
    expect_failure(m("{% a = [1] %}\n{% a << a %}\n{{ a.flatten }}"), "m", "cyclic")
    expect_failure(m("{% h = {} of Nil => Nil %}\n{% h[:self] = h %}\n{{h}}"), "m", "cyclic")
    expect_failure(m("{% a = [1] %}\n{% for i in 1..80 %}\n{% a = [a] %}\n{% end %}\n{{a}}"), "m", "nesting")
  end

  it "stops a collection one element past the cap" do
    cap = Macros::Interpreter::MAX_COLLECTION_SIZE
    expect_expansion(m("{% a = [0] * #{cap} %}{{ a.size }}"), "m", cap.to_s)
    expect_failure(m("{% a = [0] * #{cap} %}\n{% a << 1 %}"), "m", "collection")
    expect_expansion(m("{% s = \"ab\" * 4 %}{{ s.size }}"), "m", "8", max_output: 8)
    expect_expansion(m("{{ ([0] * 2).size }}"), "m", "2")
  end

  it "bounds flattening shared arrays by steps, nesting and collection size" do
    expect_expansion(m("{% a = [1, 2] %}{{ [a, a].flatten }}"), "m", "[1, 2, 1, 2]")
    expect_failure(m("{% a = [1] %}{% for i in 1..25 %}{% a = [a, a] %}{% end %}{% a.flatten %}"),
      "m", "steps", step_limit: 1_000)
    expect_failure(m("{% a = [1] %}{% for i in 1..80 %}{% a = [a] %}{% end %}{% a.flatten %}"),
      "m", "nesting")
    cap = Macros::Interpreter::MAX_COLLECTION_SIZE
    expect_failure(m("{% a = [0] * #{cap} %}{% [a, [1]].flatten %}"),
      "m", "collection", step_limit: cap * 2)
  end

  it "bounds formatting even when the result never reaches expansion output" do
    dag = "{% a = [1] %}{% for i in 1..25 %}{% a = [a, a] %}{% end %}"
    %w(stringify symbolize id join splat).each do |method|
      expect_failure(m(dag + "{% x = a.#{method} %}"), "m", "exceeded 64 bytes", max_output: 64)
    end
    expect_failure(m(dag + %({% x = "text" + a %})), "m", "exceeded 64 bytes", max_output: 64)
    expect_failure(m(dag + %({% x = "value: \#{a}" %})), "m", "exceeded 64 bytes", max_output: 64)
    expect_failure(m(dag + "{% x = {item: a}.double_splat %}"), "m", "exceeded 64 bytes", max_output: 64)
  end

  it "counts separator and suffix bytes cumulatively during join and splat" do
    expect_expansion(m(%({% s = [1, 2, 3].join("é") %}{{ s.size }})), "m", "5", max_output: 7)
    expect_failure(m(%({% s = [1, 2, 3].join("é") %})), "m", "exceeded 6 bytes", max_output: 6)
    expect_expansion(m(%({{ [1, 2].splat("é") }})), "m", "1, 2é", max_output: 8)
    expect_failure(m(%({% s = [1, 2].splat("é") %})), "m", "exceeded 5 bytes", max_output: 5)
  end
end

describe "Macros::Expander inline tag scanning" do
  it "expands stdlib getter!/property! and class_getter! string patterns with quoted # and ." do
    expect_expansion(m(%q(x = "{{"#".id}}")), "m", %(x = "#"))

    getter_bang = %q(
      macro getter!(*names)
        {% for name in names %}
          {% if name.is_a?(TypeDeclaration) %}
            {% var_name = name.var.id %}
            {% type = name.type %}
            @{{name}}?
          {% else %}
            {% var_name = name.id %}
            {% type = nil %}
          {% end %}

          def {{var_name}}? {% if type %} : {{type}}? {% end %}
            @{{var_name}}
          end

          def {{var_name}} {% if type %} : {{type}} {% end %}
            if (%value = @{{var_name}}).nil?
              ::raise ::NilAssertionError.new("{{@type.id}}{{"#".id}}{{var_name}} cannot be nil")
            else
              %value
            end
          end
        {% end %}
      end
    )
    expanded = MacroSpec.expand!(getter_bang, "getter! name : String", host: TypeNodeHost.new)
    expanded.should contain %(::raise ::NilAssertionError.new("main#name cannot be nil"))
    expanded.should contain "def name?  : String?"
    expanded.should contain "def name  : String"

    class_getter_bang = %q(
      macro class_getter!(*names)
        {% for name in names %}
          {% var_name = name.is_a?(TypeDeclaration) ? name.var.id : name.id %}
          ::raise ::NilAssertionError.new("{{@type.id}}{{".".id}}{{var_name}} cannot be nil")
        {% end %}
      end
    )
    expanded_class = MacroSpec.expand!(class_getter_bang, "class_getter! backend : String", host: TypeNodeHost.new)
    expanded_class.should contain %(::raise ::NilAssertionError.new("main.backend cannot be nil"))
  end

  it "skips string, char, percent, regex literals and comments inside {{ }} and {% %}" do
    # `#`, `}}`, and `\\` inside quoted strings inside `{{ ... }}`
    expect_expansion(m(%q(x = "{{ "a#b}}c".id }}")), "m", %(x = "a#b}}c"))
    expect_expansion(m(%q(x = "{{ ("a\\" + "b}}").id }}")), "m", %(x = "a\\b}}"))

    # `\"`, `}}`, and `%}` inside percent/string literals in `{{ ... }}` and `{% ... %}`
    expect_expansion(m(%q(x = "{{ %(a\"b}}).id }}")), "m", %(x = "a"b}}"))
    expect_expansion(m(%q(x = %({{ "a\"b}}".id }}))), "m", %(x = %(a"b}})))
    expect_expansion(m(%q(x = %({% s = "a\"b%}" %}{{s.id}}))), "m", %(x = %(a"b%})))

    # `#`, `}}`, and `%}` inside `{% ... %}` inside string macro_content
    expect_expansion(m(%q(x = "{% s = "a#b}}" %}{{s.id}}")), "m", %(x = "a#b}}"))
    expect_expansion(m(%q(x = "{% s = %(%}) %}{{s.id}}")), "m", %(x = "%}"))

    # Char literals, nested interpolations, tight braces, comments, division, and regexes
    expect_expansion(m(%q(x = "{{ '#'.id }}{{ '}'.id }}")), "m", %(x = "#}"))
    expect_expansion(m(%q(x = "{{ "#{"#".id}}}".id }}")), "m", %(x = "#}}"))
    expect_expansion(m(%q(x = "{{ {1, 2}}}")), "m", %(x = "{1, 2}"))
    expect_expansion(m(%q(x = "{{"#".id # comment }}
}}")), "m", %(x = "#"))
    expect_expansion(m(%q(x = "{{ 8 / 2 }}")), "m", %(x = "4.0"))
    expect_expansion(m(%q(x = "{{ "a}b".gsub(/}/, "#").id }}")), "m", %(x = "a#b"))
  end
end
