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

private class NameRef < Macros::TypeRef
  getter id : String

  def initialize(@id : String)
  end

  def to_s(io : IO) : Nil
    io << @id
  end

  def ==(other : Macros::TypeRef) : Bool
    other.is_a?(NameRef) && other.id == @id
  end

  def call(
    method : String,
    args : Array(Macros::Value),
    named : Array(Macros::NamedV),
    block : Macros::CallBlock?,
    interp : Macros::Interpreter,
  ) : Macros::Value?
    nil
  end
end

# Maps a path written in macro code to a `NameRef` id. Missing paths stay unresolved.
private class PathHost < Macros::Host
  def initialize(@paths : Hash(String, String))
  end

  def resolve_path(text : String) : Macros::TypeRef | Syntax::Node | Nil
    @paths[text]?.try { |id| NameRef.new(id) }
  end
end

private def inline_node(src : String) : Syntax::Node
  MacroSpec.parse_root(src).named_child(0).not_nil!
end

private def expand_inline(src : String, *, vars : Hash(String, Macros::Value)? = nil, file_id = FileId.new(1_u32)) : Macros::SpanResult
  Macros::Expander.new.expand_inline_with_spans(inline_node(src), "inline.cr", file_id, vars: vars)
end

private def find_kind(src : String, & : Syntax::Node -> Bool) : Syntax::Node
  found : Syntax::Node? = nil
  MacroSpec.parse_root(src).walk do |n|
    if yield n
      found = n
      false
    else
      true
    end
  end
  found.not_nil!
end

private def find_def(src : String, name : String) : Syntax::Node
  find_kind(src) do |n|
    (n.kind.method_def? || n.kind.abstract_method_def?) && n.field_text(Syntax::Field::Name) == name
  end
end

private def expand_hook(
  macro_src : String,
  trigger : Syntax::Node?,
  trigger_range : TextRange,
  *,
  args : Array(Macros::Value) = [] of Macros::Value,
  host : Macros::Host = Macros::Host.new,
  trigger_file = FileId.new(3_u32),
  macro_file = FileId.new(4_u32),
) : Macros::SpanResult
  macro_def = MacroSpec.find_macro_def(macro_src)
  Macros::Expander.new(host).expand_hook_with_spans(
    macro_def, trigger, "hook.cr", trigger_file, trigger_range, macro_file, args: args)
end

private class DefBodyTestHost < Macros::Host
  def initialize(@type_name : String, @def_node : Syntax::Node)
  end

  def at_type : Macros::Value?
    Macros::TypeNodeV.new(NameRef.new(@type_name))
  end

  def at_def : Macros::Value?
    Macros::NodeV.new(@def_node, "Def")
  end

  def flag?(name : String) : Bool?
    name == "unix"
  end
end

private def norm(res : Macros::SpanResult | Macros::Result) : String
  res.ok?.should be_true, res.failure.try(&.message)
  MacroSpec.normalize(res.text.not_nil!)
end

private def num_var(n : Int) : Macros::NumV
  Macros::NumV.new(n.to_i64)
end

private def parse_decl(src : String)
  f0 = FileId.new(0_u32)
  tree = Syntax::Parser.new.parse(src)
  trees = {f0 => tree} of FileId => Syntax::Tree
  loader = ->(site : Site) : Syntax::Node? do
    t = trees[site.file]? || return nil
    r = site.item.range
    node = t.node_at(r.start, r.end, named: true)
    while n = node
      return n if (n.kind.method_def? || n.kind.const_assign? || n.kind.macro_def?) && n.range == r
      node = n.parent
    end
    nil
  end
  {f0, Items::Lower.lower(tree), loader}
end

private def expand_decl(macro_src : String, host : DeclHost, file : FileId) : Macros::SpanResult
  parser = Syntax::Parser.new
  macro_def = parser.parse(macro_src).root.named_children.find(&.kind.macro_def?).not_nil!
  call_node = parser.parse("m").root.named_children.first.not_nil!
  Macros::Expander.new(host).expand_with_spans(macro_def, call_node, "test.cr", file)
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
    f1 = expect_failure "macro m(*deps)\n{{deps.size}}\nend", "m(1 +)", "parse error in call arguments"
    f1.in_caller.should be_true

    f2 = expect_failure "module Di\n  macro provide(*deps, as name = nil, &block)\n{{deps.size}}\n  end\nend",
      "Di.provide(1 +) { |x| x }", "parse error in call arguments"
    f2.in_caller.should be_true

    f3 = expect_failure "macro m(*deps)\n{{deps.size}}\nend", "m 1 +", "parse error in call arguments"
    f3.in_caller.should be_true

    f4 = expect_failure "module Di\n  macro [](*args)\n{{args.size}}\n  end\nend", "Di[1 +]", "parse error in call arguments"
    f4.in_caller.should be_true

    # A parse error isolated inside the block body must not reject valid call arguments.
    expect_expansion "macro m(a, &block)\n{{a}}\nend", "m(1) { if }", "1"
  end

  it "binds keyword-named arguments in macro calls" do
    f = expect_failure "macro m(*deps)\n{{deps.size}}\nend", "m(as: 3)", "no parameter named 'as'"
    f.in_caller.should be_true

    expect_expansion "module Di\n  macro provide(*deps, as name = nil, &block)\n{{deps.size}}|{{name}}\n  end\nend",
      "Di.provide(as: :primary) { |x| x }", "0|:primary"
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
      "m", %{2|"a"|"ab"|["a", "b"] of ::String|"axc"|"AB"|"ab"|"foo_bar"|"FooBar"|true|true|"x"|"a+b+c"|12}
  end

  it "supports number methods" do
    expect_expansion m(%[{{ 3 - 1 }}|{{ 2 * 4 }}|{{ 7 / 2 }}|{{ 7 % 3 }}|{{ 2 ** 3 }}|{{ 1 < 2 }}|{{ 2 <= 2 }}|{{ 3 > 2 }}|{{ 3 >= 4 }}|{{ 1 <=> 2 }}]),
      "m", "2|8|3.5|1|8|true|true|true|false|-1"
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
    expect_expansion "macro m(a)\n{{a.class_name}}|{{a.name.stringify}}\nend", "m(foo(1, x: 2))", %["Call"|"foo"]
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
    expect_expansion m("{% list = [] of Nil %}{% for x in [1, 2] %}{% list << x %}{% end %}{{ list }}"), "m", "[1, 2] of Nil"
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
    expect_expansion em.call("{{ e }}"), "m([] of Int32)", "[] of Int32"
    expect_expansion em.call("{{ e }}"), "m([1, 2] of Int32)", "[1, 2] of Int32"
    expect_expansion em.call("{{ e }}"), "m({} of String => Int32)", "{} of String => Int32"
    expect_expansion em.call("{{ e }}"), %(m({"a" => 1} of String => Int32)), %({"a" => 1} of String => Int32)
    expect_expansion m("{% a = [] of Nil %}{{ a }}"), "m", "[] of Nil"
    expect_expansion m("{% h = {} of String => Int32 %}{{ h }}"), "m", "{} of String => Int32"
    # `of`/`of_key`/`of_value` (compiler: the `of` node or Nop).
    expect_expansion m("{% a = [] of Int32 %}{{ a.of }}"), "m", "Int32"
    expect_expansion m("{% a = [1] %}{{ a.of }}"), "m", ""
    expect_expansion m("{% h = {} of String => Int32 %}{{ h.of_key }}|{{ h.of_value }}"), "m", "String|Int32"
    # The compiler builds derived collections without `of`
    # (klass.new(elements) in interpret_array_or_tuple_method); in-place
    # mutation keeps it.
    expect_expansion m("{% a = [1, 2] of Int32 %}{{ a + [3] }}"), "m", "[1, 2, 3]"
    expect_expansion m("{% a = [] of Int32 %}{% a << 1 %}{{ a }}"), "m", "[1] of Int32"
    # `of` participates in equality (compiler def_equals includes it).
    expect_expansion m("{{ [1] == [1] of Int32 }}"), "m", "false"
    expect_expansion m("{% a = [] of Int32 %}{% b = [] of Int32 %}{{ a == b }}"), "m", "true"
    # Typed literals emit without wrapping parens (matching Crystal's to_s).
    expect_expansion em.call("({{ e }}).size"), "m([] of Int32)", "([] of Int32).size"
    expect_expansion em.call("({{ e }})[0]"), "m([1] of Int32)", "([1] of Int32)[0]"
    expect_expansion em.call("{{ e }} + {{ e }}"), "m([] of Int32)", "[] of Int32 + [] of Int32"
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

  it "supports yield with arguments substituting block params" do
    MacroSpec.expand!(m("{{yield 42}}"), "m { |n| {{ n }} + 1 }").strip.should eq "begin\n42 + 1 end"
  end

  it "parses type expressions with parse_type" do
    MacroSpec.expand!(m(%( {{ parse_type("Int32 | String").class_name }}:{{ parse_type("Array(Int32)").class_name }} )), "m").strip
      .should eq %("Union":"Generic")
  end

  it "expands unescaped {{ }} inside strings within escaped macro directives" do
    src = <<-CR
      macro define_adder(suffix)
        macro add_{{ suffix.id }}(name)
          \\{% puts "@escaped_{{ suffix.id }} \#{name.id}" %}
          def cf_{{ suffix.id }}_\\{{ name.id }}; end
        end
      end
      CR
    out = MacroSpec.expand!(src, "define_adder(gen)")
    out.should contain(%( {% puts "@escaped_gen \#{name.id}" %}).strip)
    out.should contain("def cf_gen_{{ name.id }}; end")
  end

  it "fails on unknown identifiers" do
    expect_failure m("{{bogus}}"), "m", "undefined macro variable or method"
  end

  it "fails cleanly on invalid regex, arithmetic overflow/div-by-zero, and bad char codepoints" do
    expect_failure m("{{ \"a\".gsub(/(/, \"b\") }}"), "m", "invalid regex"
    expect_failure m("{{ 100_i64 ** 100 }}"), "m", "Arithmetic overflow"
    expect_failure m("{{ 1 // 0 }}"), "m", "division by zero"
    expect_failure m("{{ 'a' + 2_000_000 }}"), "m", "invalid char codepoint"
  end

  it "turns unexpected internal exceptions into an internal-error failure" do
    res = MacroSpec.expand(m("{{ Foo }}"), "m", CrashingHost.new)
    res.ok?.should be_false
    res.failure.not_nil!.message.should contain("internal error: RuntimeError: boom")
  end

  it "matches bind semantics in hook binding for bare splats and extern-named splats" do
    # #56: bare `*` separator rejects extra positional args; `*ext args` binds internal name `args`.
    bare_tree = Syntax::Parser.parse("macro method_added(*, opt = 1)\n  {{opt}}\nend")
    bare_def = bare_tree.root.named_child(0).not_nil!
    res = Macros::Expander.new.expand_hook_with_spans(
      bare_def, bare_def, "test.cr", FileId.new(0_u32), bare_def.range,
      args: [Macros::NumV.new(1_i64).as(Macros::Value)],
    )
    res.ok?.should be_false
    res.failure.not_nil!.message.should contain("wrong number of arguments")

    ext_tree = Syntax::Parser.parse("macro method_added(*ext args)\n  {{args.size}}\nend")
    ext_def = ext_tree.root.named_child(0).not_nil!
    res2 = Macros::Expander.new.expand_hook_with_spans(
      ext_def, ext_def, "test.cr", FileId.new(0_u32), ext_def.range,
      args: [Macros::NumV.new(1_i64).as(Macros::Value), Macros::NumV.new(2_i64).as(Macros::Value)],
    )
    res2.ok?.should be_true, res2.failure.try(&.message)
    res2.text.not_nil!.strip.should eq "2"
  end

  it "fails on has_attribute?" do
    expect_failure m("{{1.has_attribute?(:x)}}"), "m", "unsupported method"
  end
end

# Fake TypeRef/host for the TypeNode plumbing; the DefMap-backed
# MacroTypeRef is covered in spec/types/macro_call_spec.cr.
private class CrashingHost < Macros::Host
  def resolve_path(text : String) : Macros::TypeRef | Macros::Value | Syntax::Node | Nil
    raise RuntimeError.new("boom")
  end
end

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
  it "compares MacroId symmetrically with StringLiteral/SymbolLiteral in ==, but not in structural includes?" do
    MacroSpec.expand!("macro m\n{{ \"a\".id == \"a\" }} {{ :a.id == :a }} {{ \"a\" == \"a\".id }} {{ :a == :a.id }} {{ [\"a\"].includes?(\"a\".id) }}\nend", "m").strip.should eq "true true true true false"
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

describe "inline macro expansion" do
  it "expands for, if, unless, begin, and expressions" do
    file_id = FileId.new(7_u32)
    vars = {} of String => Macros::Value
    vars["keep"] = num_var(9)
    vars["xs"] = Macros::ArrV.new([num_var(1).as(Macros::Value), num_var(2).as(Macros::Value)])

    for_res = expand_inline("{% for x, i in xs %}{{x}}-{{i}},{% end %}\n", vars: vars, file_id: file_id)
    norm(for_res).should eq "1-0,2-1,"
    for_res.skipped_file?.should be_false
    for_res.span_map.not_nil!.call_file.should eq file_id
    vars.has_key?("keep").should be_true
    vars.has_key?("xs").should be_true
    vars.has_key?("x").should be_false

    norm(expand_inline("{% if false %}yes{% else %}no{% end %}\n")).should eq "no"
    norm(expand_inline("{% if true %}yes{% else %}no{% end %}\n")).should eq "yes"
    norm(expand_inline("{% unless false %}u{% else %}n{% end %}\n")).should eq "u"
    norm(expand_inline("{% unless true %}u{% else %}n{% end %}\n")).should eq "n"
    norm(expand_inline("{% begin %}hello{% end %}\n")).should eq "hello"

    expr = expand_inline("{{ 1 }}\n", file_id: file_id)
    norm(expr).should eq "1"
    expr.span_map.should_not be_nil
    expr.failure.should be_nil
  end

  it "shares vars across inline expansions in the same scope" do
    vars = {} of String => Macros::Value
    assign = expand_inline("{% x = 1 %}\n", vars: vars)
    assign.ok?.should be_true
    assign.text.should eq ""
    vars["x"]?.should be_a(Macros::NumV)
    vars["x"].as(Macros::NumV).num.should eq 1_i64

    norm(expand_inline("{{ x }}\n", vars: vars)).should eq "1"
    norm(expand_inline("{% begin %}{% x = x + 1 %}{{ x }}{% end %}\n", vars: vars)).should eq "2"
    vars["x"].as(Macros::NumV).num.should eq 2_i64
  end

  it "rolls vars back when an inline macro fails" do
    vars = {} of String => Macros::Value
    expand_inline("{% x = 1 %}\n", vars: vars).ok?.should be_true

    failed = expand_inline("{% begin %}{% x = 5 %}{% y = 9 %}{% raise \"boom\" %}{% end %}\n", vars: vars)
    failed.ok?.should be_false
    failed.skipped_file?.should be_false
    failed.failure.not_nil!.message.should contain("boom")
    vars.has_key?("y").should be_false
    vars["x"].as(Macros::NumV).num.should eq 1_i64

    bad = expand_inline("def foo\nend\n", vars: vars)
    bad.ok?.should be_false
    bad.failure.not_nil!.message.should contain("unsupported inline macro node")
    vars["x"].as(Macros::NumV).num.should eq 1_i64
  end

  it "skip_file keeps earlier output and later var writes" do
    vars = {} of String => Macros::Value
    expand_inline("{% x = 1 %}\n", vars: vars).ok?.should be_true

    skipped = expand_inline("{% begin %}\nbefore\n{% x = 7 %}\n{% skip_file if true %}\nafter\n{% end %}\n", vars: vars)
    skipped.skipped_file?.should be_true
    skipped.ok?.should be_true
    skipped.failure.should be_nil
    skipped.text.not_nil!.should contain("before")
    skipped.text.not_nil!.should_not contain("after")
    skipped.span_map.should_not be_nil
    vars["x"].as(Macros::NumV).num.should eq 7_i64

    nested = expand_inline("{% if true %}{% skip_file %}{% end %}\n", vars: vars)
    nested.skipped_file?.should be_true
    nested.ok?.should be_true
  end

  it "does not skip when the condition is false" do
    kept = expand_inline("{% begin %}\nbefore\n{% skip_file if false %}\nafter\n{% end %}\n")
    kept.skipped_file?.should be_false
    kept.ok?.should be_true
    text = kept.text.not_nil!
    text.should contain("before")
    text.should contain("after")

    alone = expand_inline("{% skip_file if false %}\n")
    alone.skipped_file?.should be_false
    alone.ok?.should be_true

    guarded = expand_inline("{% if false %}{% skip_file %}{% end %}\n")
    guarded.skipped_file?.should be_false
    guarded.ok?.should be_true
  end

  it "warning does not fail the expansion" do
    res = expand_inline("{% begin %}{% warning \"careful\" %}ok{% end %}\n")
    res.ok?.should be_true
    res.failure.should be_nil
    res.skipped_file?.should be_false
    norm(res).should eq "ok"
  end

  it "skip_file and warning work from Expander#expand" do
    skipped = MacroSpec.expand("macro m\nbefore\n{% skip_file %}\nafter\nend\n", "m")
    skipped.skipped_file?.should be_true
    skipped.ok?.should be_true
    skipped.failure.should be_nil
    skipped.text.not_nil!.should contain("before")
    skipped.text.not_nil!.should_not contain("after")

    plain = MacroSpec.expand("macro m\nhello\nend\n", "m")
    plain.skipped_file?.should be_false
    plain.ok?.should be_true

    warned = MacroSpec.expand("macro m\n{% warning \"x\" %}\nok\nend\n", "m")
    warned.ok?.should be_true
    warned.skipped_file?.should be_false
    warned.text.not_nil!.should contain("ok")

    macro_def = MacroSpec.find_macro_def("macro m\nkeep\n{% skip_file %}\ndrop\nend\n")
    call = MacroSpec.parse_root("m\n").named_child(0).not_nil!
    spanned = Macros::Expander.new.expand_with_spans(macro_def, call, "c.cr", FileId.new(1_u32), FileId.new(2_u32))
    spanned.skipped_file?.should be_true
    spanned.span_map.should_not be_nil
    spanned.text.not_nil!.should contain("keep")
    spanned.text.not_nil!.should_not contain("drop")
  end

  it "rejects @top_level and @def without host context" do
    top = MacroSpec.expand("macro m\n{{ @top_level }}\nend\n", "m")
    top.ok?.should be_false
    top.failure.not_nil!.message.should contain("@top_level")

    d = MacroSpec.expand("macro m\n{{ @def }}\nend\n", "m")
    d.ok?.should be_false
    d.failure.not_nil!.message.should contain("@def")
  end
end

describe "hook macro expansion" do
  it "expands 0-arg hooks and optional splat, double splat, and block" do
    trigger_src = "class Foo\nend\ninclude M\nextend M\n"
    class_node = find_kind(trigger_src, &.kind.class_def?)
    include_node = find_kind(trigger_src, &.kind.include?)
    extend_node = find_kind(trigger_src, &.kind.extend?)

    {
      {"inherited", class_node},
      {"included", include_node},
      {"extended", extend_node},
    }.each do |(hook, node)|
      src = "macro #{hook}\n#{hook} {{__LINE__}}\nend\n"
      res = expand_hook(src, node, node.range)
      norm(res).should eq "#{hook} #{node.lines[0] + 1}"
      res.skipped_file?.should be_false
      res.span_map.not_nil!.call_range.should eq node.range
    end

    finished_src = "\n\nmacro finished\n{{__LINE__}}\nend\n"
    finished_def = MacroSpec.find_macro_def(finished_src)
    range = TextRange.new(4_u32, 9_u32)
    trigger_file = FileId.new(8_u32)
    macro_file = FileId.new(9_u32)
    finished = expand_hook(finished_src, nil, range, trigger_file: trigger_file, macro_file: macro_file)
    norm(finished).should eq (finished_def.lines[0] + 1).to_s
    map = finished.span_map.not_nil!
    map.call_file.should eq trigger_file
    map.call_range.should eq range
    map.segments.any? { |s| s.kind.macro_def? && s.file == macro_file }.should be_true

    defaults = <<-CR
      macro finished(a = 1, *rest, **opts, &block)
        {{a}}|{{rest.empty?}}|{{opts.empty?}}|{{block.nil?}}
      end
      CR
    norm(expand_hook(defaults, nil, range)).should eq "1|true|true|true"
  end

  it "expands method_added with a Def node and fails closed on arity mismatch" do
    macro_src = <<-CR
      macro method_added(method, *rest, **opts, &block)
        {{method.name}}|{{rest.size}}|{{opts.empty?}}|{{block.nil?}}
      end
      CR
    def_node = find_def("def foo\nend\n", "foo")
    res = expand_hook(macro_src, def_node, def_node.range, args: [Macros::NodeV.new(def_node, "Def").as(Macros::Value)])
    norm(res).should eq "foo|0|true|true"

    none = expand_hook("macro method_added\nend\n", def_node, def_node.range, args: [Macros::NodeV.new(def_node, "Def").as(Macros::Value)])
    none.ok?.should be_false
    none.failure.not_nil!.message.should contain("wrong number of arguments")

    missing = expand_hook("macro inherited(x)\nend\n", nil, TextRange.empty(0_u32))
    missing.ok?.should be_false
    missing.failure.not_nil!.message.should contain("wrong number of arguments")
  end

  it "reads Def name, receiver, visibility, params, and annotations" do
    defs = <<-CR
      @[Foo(1)]
      # kept
      @[Bar]
      private abstract def self.hidden(a : Int32 = 1, *rest, b : String, **opts, &blk) : Bool forall T, U

      protected def mid
        yield
      end

      def plain(x)
        x
      end

      def star(*xs)
      end

      def yielder
        yield
      end

      @[Foo]
      def ext(external name : Int32 = 3, &blk)
        yield
      end
      CR

    summary = <<-CR
      macro method_added(method)
        name={{method.name}}
        recv={{method.receiver.class_name}}
        vis={{method.visibility}}
        abs={{method.abstract?}}
        n={{method.args.size}}
        names={{method.args.map(&.name).join(",")}}
        splat={{method.splat_index}}
        ds={{method.double_splat.nil?}}
        ba={{method.block_arg.nil?}}
        blk={{method.accepts_block?}}
        fv={{method.free_vars.join(",")}}
        anns={{method.annotations.size}}
        foo={{method.annotations(Foo).size}}
        bar={{method.annotations(Bar).size}}
        foo_nil={{method.annotation(Foo).nil?}}
        bar_nil={{method.annotation(Bar).nil?}}
      end
      CR
    # Resolved ids differ from the path text, so a hit is TypeRef equality.
    host = PathHost.new({"Foo" => "canon-foo", "Bar" => "Bar"})

    run = ->(name : String) do
      node = find_def(defs, name)
      expand_hook(summary, node, node.range, args: [Macros::NodeV.new(node, "Def").as(Macros::Value)], host: host)
    end

    norm(run.call("hidden")).should eq(
      "name=hidden recv=\"Var\" vis=:private abs=true n=3 names=\"a,rest,b\" splat=1 ds=false ba=false blk=true fv=\"T,U\" anns=2 foo=1 bar=1 foo_nil=false bar_nil=false"
    )
    norm(run.call("mid")).should eq(
      "name=mid recv=\"Nop\" vis=:protected abs=false n=0 names=\"\" splat=nil ds=true ba=true blk=true fv=\"\" anns=0 foo=0 bar=0 foo_nil=true bar_nil=true"
    )
    norm(run.call("plain")).should eq(
      "name=plain recv=\"Nop\" vis=:public abs=false n=1 names=\"x\" splat=nil ds=true ba=true blk=false fv=\"\" anns=0 foo=0 bar=0 foo_nil=true bar_nil=true"
    )
    norm(run.call("star")).should eq(
      "name=star recv=\"Nop\" vis=:public abs=false n=1 names=\"xs\" splat=0 ds=true ba=true blk=false fv=\"\" anns=0 foo=0 bar=0 foo_nil=true bar_nil=true"
    )
    norm(run.call("yielder")).should eq(
      "name=yielder recv=\"Nop\" vis=:public abs=false n=0 names=\"\" splat=nil ds=true ba=true blk=true fv=\"\" anns=0 foo=0 bar=0 foo_nil=true bar_nil=true"
    )
    norm(run.call("ext")).should eq(
      "name=ext recv=\"Nop\" vis=:public abs=false n=1 names=\"external\" splat=nil ds=true ba=false blk=true fv=\"\" anns=1 foo=1 bar=0 foo_nil=false bar_nil=true"
    )

    detail = <<-CR
      macro method_added(method)
        {{method.args[0].name}}/{{method.args[0].internal_name}}/{{method.args[0].restriction}}/{{method.args[0].default_value}}
        {{method.args[2].name}}/{{method.args[2].restriction}}/{{method.args[2].default_value.nil?}}
        {{method.double_splat}}
        {{method.block_arg.name}}
        {{method.annotation(Foo)[0]}}
        {{method.annotation(Bar).args.size}}
        {{__LINE__}}
      end
      CR
    hidden = find_def(defs, "hidden")
    hidden_res = expand_hook(detail, hidden, hidden.range, args: [Macros::NodeV.new(hidden, "Def").as(Macros::Value)], host: host)
    norm(hidden_res).should eq("a/a/Int32/1 b/String/true opts blk 1 0 #{hidden.lines[0] + 1}")

    ext_detail = <<-CR
      macro method_added(method)
        {{method.args[0].name}}/{{method.args[0].internal_name}}/{{method.args[0].restriction}}/{{method.args[0].default_value}}
        {{method.block_arg.name}}
      end
      CR
    ext = find_def(defs, "ext")
    norm(expand_hook(ext_detail, ext, ext.range, args: [Macros::NodeV.new(ext, "Def").as(Macros::Value)], host: host)).should eq(
      "external/name/Int32/3 blk"
    )

    # `Wanted` prints as Foo; the annotation path itself does not resolve.
    fallback = PathHost.new({"Wanted" => "Foo"})
    fallback_macro = "macro method_added(method)\n{{method.annotation(Wanted).nil?}}\nend\n"
    norm(expand_hook(fallback_macro, ext, ext.range, args: [Macros::NodeV.new(ext, "Def").as(Macros::Value)], host: fallback)).should eq("false")

    # A resolved path that is a different type must not fall back to the printed name.
    strict = PathHost.new({"Foo" => "not-foo", "Ask" => "Foo"})
    strict_macro = "macro method_added(method)\n{{method.annotation(Ask).nil?}}\nend\n"
    norm(expand_hook(strict_macro, ext, ext.range, args: [Macros::NodeV.new(ext, "Def").as(Macros::Value)], host: strict)).should eq("true")
  end
end

describe "Macros::Expander MacroId and SymbolLiteral string transforms" do
  it "preserves MacroId across string-returning methods and adds StringLiteral#identify" do
    src = <<-CR
      macro m
        {% mid = "Foo::Bar-baz".id %}
        {{ mid.gsub(/::/, ".").is_a?(MacroId) }}
        {{ mid.gsub(/::/, ".").underscore.is_a?(MacroId) }}
        {{ mid.tr(":", "_").is_a?(MacroId) }}
        {{ mid.sub("-", "_").is_a?(MacroId) }}
        {{ mid.upcase.is_a?(MacroId) }}
        {{ mid.downcase.is_a?(MacroId) }}
        {{ mid.capitalize.is_a?(MacroId) }}
        {{ "foo_bar".id.camelcase.is_a?(MacroId) }}
        {{ "foo bar".id.titleize.is_a?(MacroId) }}
        {{ " x ".id.strip.is_a?(MacroId) }}
        {{ " x ".id.lstrip.is_a?(MacroId) }}
        {{ " x ".id.rstrip.is_a?(MacroId) }}
        {{ "x\n".id.chomp.is_a?(MacroId) }}
        {{ "abc".id.reverse.is_a?(MacroId) }}
        {{ "a".id.ljust(3, "_").is_a?(MacroId) }}
        {{ "a".id.rjust(3, "_").is_a?(MacroId) }}
        {{ (mid + "_x").is_a?(MacroId) }}
        {{ ("a".id * 2).is_a?(MacroId) }}
        {{ mid[0..2].is_a?(MacroId) }}
        {{ mid.identify.is_a?(MacroId) }}
        {{ "Foo::Bar".identify }}
        "{{ "Foo::Bar".id.gsub(/::/, ".").underscore }}"
        {{ mid.split("::")[0].is_a?(StringLiteral) }}
        {{ mid.lines[0].is_a?(StringLiteral) }}
        {{ "ab".id.chars[0].is_a?(CharLiteral) }}
        {{ mid.stringify.is_a?(StringLiteral) }}
      end
      CR
    lines = MacroSpec.expand!(src, "m").lines.map(&.strip).reject(&.empty?)
    expected = ["true"] * 20 + [%("Foo__Bar"), %("foo.bar"), "true", "true", "true", "true"]
    lines.should eq expected
  end

  it "preserves SymbolLiteral across string-returning methods" do
    src = <<-CR
      macro m
        {% sym = :foo_bar %}
        {{ sym.gsub(/_/, "-").is_a?(SymbolLiteral) }}
        {{ sym.tr("_", "-").is_a?(SymbolLiteral) }}
        {{ sym.sub("_", "-").is_a?(SymbolLiteral) }}
        {{ sym.upcase.is_a?(SymbolLiteral) }}
        {{ (sym + "_x").is_a?(SymbolLiteral) }}
        {{ (:a * 2).is_a?(SymbolLiteral) }}
        {{ sym[0..2].is_a?(SymbolLiteral) }}
        {{ sym.upcase }}
        {{ sym.split("_")[0].is_a?(StringLiteral) }}
        {{ sym.stringify.is_a?(StringLiteral) }}
      end
      CR
    lines = MacroSpec.expand!(src, "m").lines.map(&.strip).reject(&.empty?)
    lines.should eq ["true", "true", "true", "true", "true", "true", "true", ":FOO_BAR", "true", "true"]
  end
end

describe "Macros::Expander ASTNode#raise and #warning" do
  it "fails closed with ASTNode#raise anchored on caller AST nodes" do
    call_src = "check(foo)"
    call_tree = MacroSpec.parse_root(call_src)
    call_node = call_tree.named_child(0).not_nil!
    foo_node = call_node.field(Syntax::Field::Arguments).not_nil!.named_child(0).not_nil!

    macro_def = MacroSpec.find_macro_def("macro check(arg)\n  {% arg.raise \"invalid argument\" %}\nend")
    res = Macros::Expander.new.expand(macro_def, call_node, "spec.cr")
    res.ok?.should be_false
    failure = res.failure.not_nil!
    failure.message.should eq "invalid argument"
    failure.in_caller.should be_true
    failure.range.should eq foo_node.range
  end

  it "joins multiple arguments in ASTNode#raise and supports non-NodeV receivers" do
    r1 = MacroSpec.expand("macro check(arg)\n  {% arg.raise \"bad:\", arg %}\nend", "check(foo)")
    r1.ok?.should be_false
    r1.failure.not_nil!.message.should eq "bad: foo"
    r1.failure.not_nil!.in_caller.should be_true

    ["\"x\"", "1", "nil"].each do |recv|
      r = MacroSpec.expand("macro m\n  {% #{recv}.raise \"boom\" %}\nend", "m")
      r.ok?.should be_false
      r.failure.not_nil!.message.should eq "boom"
      r.failure.not_nil!.in_caller.should be_false
    end

    r_type = MacroSpec.expand("macro m\n  {% @type.raise \"on type\" %}\nend", "m", host: TypeNodeHost.new)
    r_type.ok?.should be_false
    r_type.failure.not_nil!.message.should eq "on type"
    r_type.failure.not_nil!.in_caller.should be_false
  end

  it "supports ASTNode#warning as a non-failing nil return" do
    MacroSpec.normalize(MacroSpec.expand!("macro m(arg)\n  {{ arg.warning(\"careful\") }}\nend", "m(foo)")).should eq "nil"
  end
end

describe "Macros::Expander short block syntax (&.)" do
  it "evaluates implicit calls with arguments, named arguments, and chains" do
    src = <<-CR
      macro m
        {% parts = "/users/:id".split('/').reject(&.empty?) %}
        {% params = parts.select(&.starts_with?(':')) %}
        {% lower = ["foo_bar"].map(&.camelcase(lower: true)) %}
        {{ parts }}|{{ params }}|{{ lower }}|{{ "foo?".ends_with?('?') }}|{{ "bar".includes?('a') }}|{{ "a" + 'b' }}|{{ "aba".count('a') }}
      end
      CR
    MacroSpec.normalize(MacroSpec.expand!(src, "m")).should eq %{["users", ":id"]|[":id"]|["fooBar"]|true|true|"ab"|2}
  end

  it "evaluates implicit index calls, postfix indexes, and chains" do
    src = <<-CR
      macro m
        {% cols = [{name: :updated_at}, {name: :id}] %}
        {% settings = [{decl: "x : Int32"}] %}
        {% nested = [{a: [1, 2]}] %}
        {% chained = [{a: {b: 3}}] %}
        {{ cols.map(&.[:name].stringify) }}|{{ settings.map(&.[:decl]) }}|{{ [[10, 20], [30, 40]].map(&.[1]) }}|{{ nested.map(&.[:a][1]) }}|{{ chained.map(&.[:a].[:b]) }}
      end
      CR
    MacroSpec.normalize(MacroSpec.expand!(src, "m")).should eq %{[":updated_at", ":id"]|["x : Int32"]|[20, 40]|[2]|[3]}
  end

  it "evaluates &.is_a? directly, chained, command-style, and with unions" do
    direct = <<-CR
      macro m
        {{ [1, "a", :b].select(&.is_a?(NumberLiteral)) }}|{{ [1, "a", :b].select(&.is_a?(NumberLiteral | SymbolLiteral)) }}
      end
      CR
    MacroSpec.normalize(MacroSpec.expand!(direct, "m")).should eq "[1]|[1, :b]"

    hook = <<-CR
      macro method_added(method)
        {{ method.args.any? &.restriction.is_a?(Nop) }}|{{ method.args.all? &.restriction.is_a?(Nop | Path) }}
      end
      CR
    defs = "def typed(a : Int32)\nend\ndef untyped(a : Int32, b)\nend\n"
    typed_node = find_def(defs, "typed")
    untyped_node = find_def(defs, "untyped")
    norm(expand_hook(hook, untyped_node, untyped_node.range, args: [Macros::NodeV.new(untyped_node, "Def").as(Macros::Value)])).should eq "true|true"
    norm(expand_hook(hook, typed_node, typed_node.range, args: [Macros::NodeV.new(typed_node, "Def").as(Macros::Value)])).should eq "false|true"
  end

  it "evaluates operators, unary negation, nested &., and block chains" do
    src = <<-CR
      macro m
        {{ [1, 2, 3].map(&.+ 10) }}|
        {{ [:a, :b, :a].select(&.==(:a)) }}|
        {{ [true, false].map(&.!) }}|
        {{ ["", "x"].select(&.empty?.!) }}|
        {{ [["", "a"], ["b", ""]].map(&.reject(&.empty?)) }}|
        {{ [["a"], ["b"]].select(&.includes?(["a", "c"].find(&.starts_with?("a")))) }}|
        {{ [[1, 2], [3]].map(&.select { |x| x > 1 }) }}
      end
      CR
    lines = MacroSpec.expand!(src, "m").lines.map(&.strip).reject(&.empty?)
    lines.should eq [
      "[11, 12, 13]|",
      "[:a, :a]|",
      "[false, true]|",
      %{["x"]|},
      %{[["a"], ["b"]]|},
      %{[["a"]]|},
      "[[2], [3]]",
    ]
  end

  it "does not forward extra yielded arguments to &. and supports index assignments" do
    src = <<-CR
      macro m
        {% hs = [{a: 1}, {a: 2}] %}
        {% hs.each(&.[:a] = 9) %}
        {% hs.each(&.[:a] += 10) %}
        {{ {a: 1, b: 2}.map(&.stringify) }}|{{ ["a", "b"].map_with_index(&.upcase) }}|{{ hs }}
      end
      CR
    MacroSpec.normalize(MacroSpec.expand!(src, "m")).should eq %{["a", "b"]|["A", "B"]|[{a: 19}, {a: 19}]}
  end

  it "fails closed on unsupported &. forms" do
    expect_failure "macro m\n  {{ [{a: 1}].map(&.[:a]?) }}\nend", "m", "unsupported method"
    expect_failure "macro m\n  {{ [1].map(&.@x) }}\nend", "m", "unsupported method"
    expect_failure "macro m\n  {{ [1].map(&foo) }}\nend", "m", "unsupported block argument"
  end
end

describe "Macros::Expander heredoc arguments" do
  it "converts plain, multiline, blank-first-line, multibyte, and empty heredoc args" do
    macro_src = "macro help(t)\n{{ t.class_name }}|{{ t }}\nend"

    call_basic = "help <<-TEXT\n    hello world\n  TEXT\n"
    MacroSpec.expand!(macro_src, call_basic).strip.should eq %("StringLiteral"|"  hello world")

    call_multi = "help <<-TEXT\n\n    line1\n    line2\n  TEXT\n"
    MacroSpec.expand!(macro_src, call_multi).strip.should eq %("StringLiteral"|"\\n  line1\\n  line2")

    call_utf8 = "help <<-TEXT\n    日本語\n  TEXT\n"
    MacroSpec.expand!(macro_src, call_utf8).strip.should eq %("StringLiteral"|"  日本語")

    call_empty = "help <<-A\n  A\n"
    MacroSpec.expand!(macro_src, call_empty).strip.should eq %("StringLiteral"|"")
  end

  it "keeps single-quoted heredoc arguments raw without interpolation or unescaping" do
    macro_src = "macro raw(t)\n{{ t.class_name }}|{{ t }}\nend"
    call_src = "raw <<-'TEXT'\n  foo\\nbar \#{x}\n  TEXT\n"
    MacroSpec.expand!(macro_src, call_src).strip.should eq %q("StringLiteral"|"foo\\nbar \#{x}")
  end

  it "matches multiple heredoc arguments in FIFO order" do
    macro_src = "macro pair(a, b)\n{{ a }}|{{ b }}\nend"
    call_src = "pair(<<-A, <<-B)\n    first\n  A\n    second\n  B\n"
    MacroSpec.expand!(macro_src, call_src).strip.should eq %("  first"|"  second")
  end

  it "converts interpolated heredocs to StringInterpolation and emits valid interpolated syntax" do
    macro_src = "macro help(t)\n{{ t.is_a?(StringInterpolation) }}|{{ t.expressions.size }}|{{ t }}\nend"
    call_src = "help <<-TEXT\n    \#{task_summary}\n\n  Example:\n    \"quoted\" \\\#{lit}\n  TEXT\n"
    out = MacroSpec.expand!(macro_src, call_src).strip
    parts = out.split('|', 3)
    parts[0].should eq "true"
    parts[1].should eq "3"
    parts[2].should eq %("  \#{task_summary}\\n\\nExample:\\n  \\"quoted\\" \\\#{lit}")
    Syntax::Parser.new.parse(parts[2]).has_error?.should be_false
  end

  it "supports heredoc arguments combined with a block" do
    macro_src = "macro with_blk(t)\n{{ t }}|{{ yield }}\nend"
    call_src = "with_blk(<<-TEXT) do\n    doc\n  TEXT\n  1 + 2\nend\n"
    MacroSpec.expand!(macro_src, call_src).strip.should eq %("  doc"|begin\n1 + 2\n end)
  end

  it "evaluates heredocs and multi-heredocs inside macro code" do
    src = <<-CR
      macro m
        {% x = "world" %}
        {%
          single = <<-A
              hello \#{x}
            A
        %}
        {%
          pair = [<<-B, <<-C]
              first
            B
              second
            C
        %}
        {{ single }}|{{ pair[0] }}|{{ pair[1] }}
      end
      CR
    MacroSpec.expand!(src, "m").strip.should eq %("  hello \\"world\\""|"  first"|"  second")
  end

  it "ignores heredoc_body siblings inside macro collection literals and call arguments" do
    macro_src = <<-CR
      macro inspect_hash(h, n)
        {{ h.size }}|{{ h["a"] }}|{{ h["b"] }}|{{ n }}
      end
      CR
    call_src = <<-CR
      inspect_hash(
        {
          "a" => <<-A,
            one
            A
          "b" => <<-B,
            two
            B
        },
        7
      )
      CR
    MacroSpec.expand!(macro_src, call_src).strip.should eq %(2|"one"|"two"|7)

    eval_src = <<-CR
      macro m
        {%
          h = {
            "a" => <<-A,
              one
              A
            "b" => <<-B,
              two
              B
          }
          a = [
            <<-C,
              three
              C
          ]
        %}
        {{ h.size }}|{{ h["b"] }}|{{ a.size }}|{{ a[0] }}
      end
      CR
    MacroSpec.expand!(eval_src, "m").strip.should eq %(2|"two"|1|"three")
  end
end

describe "Macros::Expander leading macro comments" do
  it "preserves single and multi-line leading comments in parameterless macros and finished hooks" do
    macro_src = <<-CR
      macro m
        # line 1
        # line 2
        def foo; end
      end
      CR
    expected = "  # line 1\n  # line 2\n  def foo; end\n"
    MacroSpec.expand!(macro_src, "m").should eq expected

    hook_src = <<-CR
      macro finished
        # line 1
        # line 2
        def foo; end
      end
      CR
    res = expand_hook(hook_src, nil, TextRange.new(0_u32, 0_u32))
    res.ok?.should be_true, res.failure.try(&.message)
    res.text.not_nil!.should eq expected
  end

  it "preserves blank-line separation between leading comments and declarations" do
    blank_before_def = "macro m\n  # not doc\n\n  def foo; end\nend"
    MacroSpec.expand!(blank_before_def, "m").should eq "  # not doc\n\n  def foo; end\n"

    blank_between_comments = "macro m\n  # c1\n\n  # c2\n  def foo; end\nend"
    MacroSpec.expand!(blank_between_comments, "m").should eq "  # c1\n\n  # c2\n  def foo; end\n"
  end

  it "excludes header inline comments and multiline parameter comments" do
    header_src = "macro m # header; not body\n  # body doc\n  def foo; end\nend"
    MacroSpec.expand!(header_src, "m").should eq "  # body doc\n  def foo; end\n"

    header_only_src = "macro m # header\nend"
    MacroSpec.expand!(header_only_src, "m").should eq ""

    param_src = "macro m(\n  # param comment\n  x\n)\n  # body doc\n  def {{x}}; end\nend"
    out = MacroSpec.expand!(param_src, "m foo")
    out.should_not contain "# param comment"
    out.should contain "# body doc"
    out.should contain "def foo; end"
  end

  it "expands macro interpolations inside leading comments and handles comment-only / CRLF macros" do
    interp_src = "macro m\n  # doc {{ 1 + 1 }}\n  def foo; end\nend"
    MacroSpec.expand!(interp_src, "m").should eq "  # doc 2\n  def foo; end\n"

    comment_only_src = "macro m\n  # only comment\nend"
    MacroSpec.expand!(comment_only_src, "m").should eq "  # only comment\n"

    crlf_src = "macro m\r\n  # doc\r\n  def foo; end\r\nend"
    MacroSpec.expand!(crlf_src, "m").should eq "  # doc\r\n  def foo; end\r\n"
  end
end

private class ValuePathHost < Macros::Host
  def initialize(@values : Hash(String, Macros::Value))
  end

  def resolve_path(text : String) : Macros::TypeRef | Macros::Value | Syntax::Node | Nil
    @values[text]?
  end
end

describe "Macros::Value primitives & HashLiteral#clear" do
  it "supports HashLiteral#clear and returns the hash" do
    src = <<-CR
      macro m
        {% h = {:a => 1, :b => 2} of Symbol => Int32 %}
        {% r = h.clear %}
        {{ h.empty? }}|{{ r.size }}|{{ h }}
      end
      CR
    MacroSpec.expand!(src, "m").strip.should eq "true|0|{} of Symbol => Int32"
  end

  it "deep_clone isolates nested container mutations" do
    inner = Macros::ArrV.new([Macros::NumV.new(1_i64).as(Macros::Value)])
    h = Macros::HashV.new(
      [Macros::PairV.new(Macros::SymV.new("list"), inner)],
      Macros::PairV.new(Macros::SymV.new("k"), Macros::NilV.new),
    )
    nt = Macros::NTupV.new([Macros::NamedV.new("h", h)])
    tup = Macros::TupV.new([nt.as(Macros::Value)])

    cloned = tup.deep_clone.as(Macros::TupV)
    cloned_nt = cloned.elems[0].as(Macros::NTupV)
    cloned_h = cloned_nt.entries[0].value.as(Macros::HashV)
    cloned_arr = cloned_h.entries[0].value.as(Macros::ArrV)
    cloned_arr.elems << Macros::NumV.new(2_i64)
    cloned_h.entries << Macros::PairV.new(Macros::SymV.new("extra"), Macros::BoolV.new(true))

    inner.elems.size.should eq 1
    h.entries.size.should eq 1
    Macros.value_digest(tup).should_not eq Macros.value_digest(cloned)
  end

  it "computes stable value_digest and fails closed on cyclic containers" do
    a1 = Macros::ArrV.new([Macros::StrV.new("ab").as(Macros::Value), Macros::StrV.new("c").as(Macros::Value)])
    a2 = Macros::ArrV.new([Macros::StrV.new("a").as(Macros::Value), Macros::StrV.new("bc").as(Macros::Value)])
    a1_dup = a1.deep_clone

    Macros.value_digest(a1).should eq Macros.value_digest(a1_dup)
    Macros.value_digest(a1).should_not eq Macros.value_digest(a2)

    cyclic = Macros::ArrV.new([] of Macros::Value)
    cyclic.elems << cyclic
    expect_raises(Macros::Failed, "cyclic macro value") do
      Macros.value_digest(cyclic)
    end
  end

  it "resolves live Macros::Value directly from Host#resolve_path" do
    arr = Macros::ArrV.new([Macros::SymV.new("ok").as(Macros::Value)], Macros::NilV.new)
    host = ValuePathHost.new({"ITEMS" => arr.as(Macros::Value)})
    src = <<-CR
      macro m
        {% ITEMS << :added %}
        {{ ITEMS.size }}:{{ ITEMS[0] }},{{ ITEMS[1] }}
      end
      CR
    MacroSpec.expand!(src, "m", host: host).strip.should eq "2::ok,:added"
    arr.elems.size.should eq 2
  end
end

# Generic/Metaclass/Pointer AST node parity (#33).
describe "Macro AST Generic/Metaclass/Pointer node parity" do
  it "unwraps Generic#type_vars, maps pointer_type and class_type, and resolves decl.type" do
    src = <<-CR
      macro inspect_decl(decl)
        cls={{ decl.type.class_name }}
        {% if decl.type.is_a?(Generic) %}
          gname={{ decl.type.name }}
          tv_count={{ decl.type.type_vars.size }}
          tv0={{ decl.type.type_vars.first.class_name }}:{{ decl.type.type_vars.first }}
        {% end %}
      end
      CR
    MacroSpec.normalize(MacroSpec.expand!(src, "inspect_decl(x : Array(String))")).should eq(
      %(cls="Generic" gname=Array tv_count=1 tv0="Path":String)
    )
    MacroSpec.normalize(MacroSpec.expand!(src, "inspect_decl(x : Hash(String, Int32))")).should eq(
      %(cls="Generic" gname=Hash tv_count=2 tv0="Path":String)
    )
    MacroSpec.normalize(MacroSpec.expand!(src, "inspect_decl(x : Int32*)")).should eq(
      %(cls="Generic" gname=::Pointer tv_count=1 tv0="Path":Int32)
    )
    MacroSpec.normalize(MacroSpec.expand!(src, "inspect_decl(x : Foo.class)")).should eq(
      %(cls="Metaclass")
    )
    MacroSpec.normalize(MacroSpec.expand!(src, "inspect_decl(x : (Int32 | String).class)")).should eq(
      %(cls="Metaclass")
    )
  end

  it "passes pointer_type and class_type decl.type through .resolve to the host" do
    host = ValuePathHost.new({
      "Int32*"                 => Macros::StrV.new("resolved_ptr").as(Macros::Value),
      "Foo.class"              => Macros::StrV.new("resolved_meta").as(Macros::Value),
      "(Int32 | String).class" => Macros::StrV.new("resolved_umeta").as(Macros::Value),
    })
    src = <<-CR
      macro res_decl(decl)
        {{ decl.type.resolve }}
      end
      CR
    MacroSpec.expand!(src, "res_decl(x : Int32*)", host: host).strip.should eq %("resolved_ptr")
    MacroSpec.expand!(src, "res_decl(x : Foo.class)", host: host).strip.should eq %("resolved_meta")
    MacroSpec.expand!(src, "res_decl(x : (Int32 | String).class)", host: host).strip.should eq %("resolved_umeta")
  end
end

# Macro type hierarchy, inherited parent dispatch, and fail-closed tables (#49, #29).
describe "Macro type hierarchy and AST node dispatch parity" do
  it "matches Crystal's macro type parent hierarchy" do
    # Def < ASTNode, External < Def (not inverted)
    Macros::TYPE_PARENTS["Def"].should eq "ASTNode"
    Macros::TYPE_PARENTS["External"].should eq "Def"
    # UnaryExpression membership matches compiler/crystal/macros/types.cr
    Macros::TYPE_PARENTS["Out"].should eq "UnaryExpression"
    Macros::TYPE_PARENTS["MacroVerbatim"].should eq "UnaryExpression"
    Macros::TYPE_PARENTS["OffsetOf"].should eq "ASTNode"
    Macros::TYPE_PARENTS["UninitializedVar"].should eq "ASTNode"
    Macros::TYPE_PARENTS["ReadInstanceVar"].should eq "ASTNode"
    # NoReturn is a known macro type (bottom type)
    Macros::KNOWN_TYPES.includes?("NoReturn").should be_true

    src = <<-CR
      macro check_def(d)
        {{ d.is_a?(Def) }},{{ d.is_a?(External) }},{{ d.is_a?(ASTNode) }},{{ d.is_a?(NoReturn) }}
      end
      CR
    MacroSpec.expand!(src, "check_def(def foo; 1; end)").strip.should eq "true,false,true,false"
  end

  it "supports Path#types and Generic#types returning [self] while failing closed on Metaclass/ProcNotation" do
    src = <<-CR
      macro show_types(decl)
        {{ decl.type.types.size }}:{{ decl.type.types.map(&.id).join(",") }}
      end
      CR
    MacroSpec.expand!(src, "show_types(x : String)").strip.should eq %(1:"String")
    MacroSpec.expand!(src, "show_types(x : Array(Int32))").strip.should eq %(1:"Array(Int32)")
    MacroSpec.expand!(src, "show_types(x : Int32 | String)").strip.should eq %(2:"Int32,String")
    MacroSpec.expand(src, "show_types(x : Foo.class)").ok?.should be_false
    MacroSpec.expand(src, "show_types(x : Int32 -> String)").ok?.should be_false
  end

  it "dispatches inherited UnaryExpression#exp and BinaryOp#left/#right" do
    unary = "macro u(x)\n{{ x.exp }}\nend"
    MacroSpec.expand!(unary, "u(!flag)").strip.should eq "flag"
    MacroSpec.expand!(unary, "u(sizeof(Int32))").strip.should eq "Int32"
    MacroSpec.expand!(unary, "u(pointerof(x))").strip.should eq "x"

    binary = "macro b(x)\n{{ x.left }}|{{ x.right }}\nend"
    MacroSpec.expand!(binary, "b(a && b)").strip.should eq "a|b"
    MacroSpec.expand!(binary, "b(a || b)").strip.should eq "a|b"
  end

  it "fails closed on explicitly unsupported top-level macro methods" do
    {"debug", "read_file?(\"a\")", "host_flag?(:linux)", "env(\"HOME\")", "run(\"./x\")"}.each do |call|
      res = MacroSpec.expand("macro m\n{% #{call} %}\nend", "m")
      res.ok?.should be_false
      res.failure.not_nil!.message.should contain("unsupported top-level macro method")
    end
  end

  it "parses %i(...) symbol arrays and quoted symbols without chopping the first character" do
    src = <<-CR
      macro tags(list)
        {% for t in list %}
          def {{ t.id }}; end
        {% end %}
      end
      CR
    MacroSpec.normalize(MacroSpec.expand!(src, "tags(%i(div span a))")).should eq(
      "def div; end def span; end def a; end"
    )
    sym = "macro m(s)\n{{ s.id }}\nend"
    MacroSpec.expand!(sym, %q(m(:"foo bar"))).strip.should eq "foo bar"
  end

  it "converts chained strings with interpolations into StringInterpolation with inner expressions" do
    src = <<-CR
      macro fmt(pattern)
        {{ pattern.class_name }}:{{ pattern.expressions.size }}:{% for part in pattern.expressions %}{% if part.is_a?(StringLiteral) %}S({{ part }}){% else %}E({{ part }}){% end %}{% end %}
      end
      CR
    call = %q(fmt("#{timestamp} - #{message}" \
      "#{data} end"))
    MacroSpec.expand!(src, call).strip.should eq %("StringInterpolation":5:E(timestamp)S(" - ")E(message)E(data)S(" end"))
  end

  it "unquotes string keys in NamedTupleLiteral and re-emits valid named tuple syntax" do
    src = <<-CR
      macro lookup(nt)
        {{ nt["en"] }}|{{ nt[:en] }}|{{ nt["foo bar"] }}|{{ nt }}
      end
      CR
    MacroSpec.expand!(src, %q(lookup({"en": 1, "foo bar": 2}))).strip.should eq %(1|1|2|{en: 1, "foo bar": 2})
  end

  it "preserves a newline before delimiters when an ArrayLiteral element ends with a line comment" do
    src = <<-CR
      macro emit_arr(xs)
        ITEMS = {{ xs }}
      end
      CR
    call = "emit_arr([foo(1 # trailing\n), bar])"
    expanded = MacroSpec.expand!(src, call)
    Syntax::Parser.new.parse(expanded).has_error?.should be_false

    # Synthetic NodeV whose raw text ends with a `# comment` on its last line.
    node = Syntax::Parser.new.parse("foo # comment").root.named_child(0).not_nil!
    arr = Macros::ArrV.new([Macros::NodeV.new(node, "Call").as(Macros::Value), Macros::NumV.new(2_i64).as(Macros::Value)])
    printed = arr.to_s
    Syntax::Parser.new.parse(printed).has_error?.should be_false
  end

  it "expands regex backreferences and supports block form in StringLiteral#gsub" do
    src = <<-'CR'
      macro m
        {{ "foo_123_bar".gsub(/([a-z]+)_(\d+)/, "\\2-\\1") }}
        {{ "a1b2".gsub(/([a-z])(\d)/) { |all, groups| "#{groups[2].id}#{groups[1].upcase.id}" } }}
      end
      CR
    MacroSpec.normalize(MacroSpec.expand!(src, "m")).should eq %("123-foo_bar" "1A2B")
  end

  it "supports NumberLiteral#//, unary +/-, ~, chr, kind, and to_number" do
    src = <<-CR
      macro m
        {{ 7 // 2 }},{{ 7.0 // 2.0 }},{{ ~0 }},{{ 65.chr }},{{ 1_u16.kind }},{{ 42_i64.to_number }},{{ 5.- }},{{ 5.+ }}
      end
      CR
    MacroSpec.expand!(src, "m").strip.should eq "3,3.0,-1,'A',:u16,42,-5,5"
    MacroSpec.expand("macro m\n{{ 7 // 0 }}\nend", "m").ok?.should be_false
    MacroSpec.expand("macro m\n{{ 1.5.~ }}\nend", "m").ok?.should be_false
  end

  it "matches MacroId symmetrically against StringLiteral and SymbolLiteral in == while keeping HashLiteral#[] structural" do
    src = <<-CR
      macro m(id_arg)
        {% h = {:en => 1, "fr" => 2} %}
        {{ "en" == id_arg.id }},{{ :en == id_arg.id }},{{ id_arg.id == :en }},{{ "en" == :en }},{{ h[:en] }},{{ h["fr"] }},{{ h[id_arg.id] }}
      end
      CR
    MacroSpec.expand!(src, "m(en)").strip.should eq "true,true,true,false,1,2,nil"
  end

  it "captures macro puts/print/p output when stdout_io is provided and stays a no-op otherwise" do
    src = <<-CR
      macro m
        {% puts "hello", :sym, 42 %}
        {% print "a", "b" %}
        {% puts "" %}
        {% p "quoted", [1, 2] %}
      end
      CR
    macro_def = MacroSpec.find_macro_def(src)
    call = MacroSpec.parse_root("m").named_child(0).not_nil!

    # Default nil stdout_io produces no output and succeeds cleanly.
    Macros::Expander.new.expand(macro_def, call, "spec.cr").ok?.should be_true

    buf = IO::Memory.new
    Macros::Expander.new(stdout_io: buf).expand(macro_def, call, "spec.cr").ok?.should be_true
    buf.to_s.should eq "hello\n:sym\n42\nab\n\"quoted\"\n[1, 2]\n"
  end

  it "matches Crystal method semantics for strings, numbers, symbols, arrays, tuples, and named tuples" do
    src = <<-CR
      macro m
        {{ "café".bytesize }}|{{ "HTTPServer".camelcase }}|{{ "FooBar".camelcase(lower: true) }}|{{ "a::b".titleize }}|{{ "ff".to_i(16) }}|{{ "abcdef"[1...-1] }}
        {{ (:"foo bar").size }}|{{ (:foo_bar).tr("_", "-") }}|{{ 1 == 1.0 }}|{{ (7 // 2.0) }}|{{ (42_i64).- }}|{{ (0xff).+ }}
        {{ [3, 1, 2, 1][1..2] }}|{{ [3, 1, 2, 1][1, 2] }}|{{ ["a", "b"].join(", ") }}|{{ ({1} * 0) }}|{{ [1].each { |x| x } }}|{{ {a: 1}.to_a }}
      end
      CR
    MacroSpec.normalize(MacroSpec.expand!(src, "m")).should eq(
      %(5|"HTTPServer"|"fooBar"|"A::b"|255|"bcde" 7|:"foo-bar"|false|3|-42_i64|255 [1, 2]|[1, 2]|"a, b"|::Tuple.new|nil|[{a, 1}])
    )
  end

  it "converts percent literals (%q, %Q, %i, %w, %r) and array-like literals to match Crystal AST" do
    src = <<-CR
      macro m(q, qq, si, sw, rx, st)
        {{ q }}|{{ qq }}|{{ si.of.class_name.id }}:{{ si.of }}:{{ si[0] }}|{{ sw.of.class_name.id }}:{{ sw.of }}:{{ sw[0] }}|{{ rx }}|{{ st.class_name.id }}:{{ st.size }}:{{ st }}
      end
      CR
    call = %q[m(%q(a\nb), %Q(a\nb), %i(foo\ bar baz), %w(hi\ there ok), %r(a/b)im, Set{1, 2})]
    MacroSpec.expand!(src, call).strip.should eq(
      %("a\\\\nb"|"a\\nb"|Path:::Symbol::"foo bar"|Path:::String:"hi there"|/a\\/b/im|ArrayLiteral:2:Set {1, 2})
    )
  end

  it "matches Crystal AST shape and accessors for index calls, named_args, bodies, visibility, and special forms" do
    # Index calls and Call#named_args -> Nop when absent
    idx_macro = <<-CR
      macro inspect_call(c)
        {{ c.class_name.id }}|{{ c.receiver }}|{{ c.name }}|{{ c.args.size }}:{{ c.args.join(",").id }}|{{ c.named_args.class_name.id }}
      end
      CR
    MacroSpec.expand!(idx_macro, "inspect_call(a[0, 1])").strip.should eq "Call|a|[]|2:0,1|Nop"
    MacroSpec.expand!(idx_macro, "inspect_call(a[0]?)").strip.should eq "Call|a|[]?|1:0|Nop"
    MacroSpec.expand!(idx_macro, "inspect_call(a[0] = 9)").strip.should eq "Call|a|[]=|2:0,9|Nop"
    MacroSpec.expand!(idx_macro, "inspect_call(a[0, k: 1])").strip.should eq "Call|a|[]|1:0|ArrayLiteral"
    MacroSpec.expand!(idx_macro, "inspect_call(foo(1))").strip.should eq "Call||foo|1:1|Nop"

    # InstanceVar/ClassVar/Global#name, VisibilityModifier, Def#body unwrapping, If/unless, UninitializedVar, begin
    shape_macro = <<-CR
      macro s(iv, cv, gv, vis, d_one, d_ens, u_if, uninit, td_iv, beg)
        {{ iv.name }}|{{ cv.name }}|{{ gv.class_name.id }}:{{ gv.name }}|{{ vis.class_name.id }}:{{ vis.visibility }}:{{ vis.exp.name }}
        {{ d_one.body.class_name.id }}|{{ d_ens.body.class_name.id }}|{{ u_if.then.class_name.id }}:{{ u_if.else.class_name.id }}
        {{ uninit.class_name.id }}:{{ uninit.var }}:{{ uninit.type }}|{{ td_iv.var.class_name.id }}:{{ td_iv.var }}|{{ beg.class_name.id }}:{{ beg.expressions.size }}
      end
      CR
    shape_call = <<-CR
      s(@a, @@b, $~, private def f; 1; end, def id(x); x; end, def c; 1; ensure; 2; end, unless flag; act; end, x = uninitialized Int32, @k : String, begin; 1; end)
      CR
    MacroSpec.normalize(MacroSpec.expand!(shape_macro, shape_call)).should eq(
      "@a|@@b|Global:$~|VisibilityModifier::private:f Var|ExceptionHandler|Nop:Call UninitializedVar:x:Int32|InstanceVar:@k|Expressions:1"
    )

    MacroSpec.expand!("macro y(n)\n{{ n.expressions.size }}:{{ n.expressions.join(\",\").id }}\nend", "y yield 1, 2").strip.should eq "2:1,2"
  end

  it "exposes synthetic Path nodes for nilable, pointer, and tuple types and expands unescaped {{ }} inside escaped \\{% %}" do
    type_macro = <<-'CR'
      macro t(a, b, c)
        {{ a.type.types.map { |x| "#{x.class_name.id}:#{x}" }.join(",").id }}|{{ b.type.name.class_name.id }}:{{ b.type.name }}|{{ c.type.name.class_name.id }}:{{ c.type.name }}:{{ c.type.type_vars.size }}
      end
      CR
    MacroSpec.expand!(type_macro, "t(x : String?, y : UInt8*, z : {Int32, Bool})").strip.should eq(
      "Path:String,Path:::Nil|Path:::Pointer|Path:::Tuple:2"
    )

    esc_macro = <<-'CR'
      macro gen(id, val)
        \{% if {{ val }} > 0 %}
          \{% puts "#{ {{ id.stringify }} }=#{ {{ val }} }:\{{ keep }}" %}
        \{% end %}
      end
      CR
    MacroSpec.normalize(MacroSpec.expand!(esc_macro, "gen(ok, 42)")).should eq(
      %({% if 42 > 0 %} {% puts "\#{ "ok" }=\#{ 42 }:{{ keep }}" %} {% end %})
    )

    # Nested brace collections emit `{ ... }` spaces so `{{` is not re-parsed as a macro tag.
    MacroSpec.expand!("macro m(t, h)\n{{ t }}|{{ h }}\nend", %(m({ {1, 2}, 3 }, { {1, 2} => "ok" }))).strip.should eq(
      %({ {1, 2}, 3 }|{ {1, 2} => "ok" })
    )
  end

  it "reads CST operators for op_assign and ranges and short-circuits ||= / &&=" do
    op_src = <<-CR
      macro op_of(expr)
        {{ expr.op.stringify }}
      end
      CR
    range_src = <<-CR
      macro range_excl(r)
        {{ r.excludes_end? }}
      end
      CR
    MacroSpec.expand!(op_src, %(op_of(h["a+="] -= 1))).strip.should eq %("-")
    MacroSpec.expand!(op_src, %(op_of(x <<= 2))).strip.should eq %("<<")
    MacroSpec.expand!(op_src, %(op_of(x >>= 1))).strip.should eq %(">>")
    MacroSpec.expand!(range_src, %(range_excl("...".."z"))).strip.should eq "false"
    MacroSpec.expand!(range_src, %(range_excl("..."..{{ "z" }}))).strip.should eq "false"
    MacroSpec.expand!(range_src, %(range_excl("a"..."z"))).strip.should eq "true"

    exec = expand_inline(<<-CR)
      {% begin %}
        {% h = {"a+=" => 10} %}
        {% h["a+="] -= 3 %}
        {% x = 1; x <<= 3; x >>= 1 %}
        {% a = nil; a ||= 42 %}
        {% b = 10; b ||= (raise "boom") %}
        {% c = nil; c &&= (raise "boom") %}
        {% d = 5; d &&= 99 %}
        {% r1 = ("...".."z").excludes_end? %}
        {% r2 = ("a"..."z").excludes_end? %}
        {{ h["a+="] }},{{ x }},{{ a }},{{ b }},{{ c }},{{ d }},{{ r1 }},{{ r2 }}
      {% end %}
      CR
    exec.ok?.should be_true
    exec.text.not_nil!.strip.should eq "7,4,42,10,nil,99,false,true"
  end

  it "expands inline macro templates inside def bodies with @type and @def" do
    src = <<-CR
      def self.make(x : Int32 = 1)
        {% begin %}
          {% if flag?(:unix) %}
            {{ @type }}::Helper.new({{ @def.name.stringify }}, {{ @def.args.size }}, x)
          {% else %}
            nil
          {% end %}
        {% end %}
      rescue ex
        "{{ @type }}" + {{ @type.stringify }}
      end
      CR
    def_node = find_def(src, "make")
    host = DefBodyTestHost.new("User", def_node)
    res = Macros::Expander.new(host).expand_def_body(def_node, "def_body.cr")
    res.ok?.should be_true, res.failure.try(&.message)
    expanded = res.text.not_nil!
    # Normal Crystal string outside `{% begin %}` stays untouched; `{{ @type.stringify }}` expands.
    expanded.should contain %(def self.make(x : Int32 = 1))
    expanded.should contain %(User::Helper.new("make", 1, x))
    expanded.should contain %("{{ @type }}" + "User")

    # Separate top-level directives inside a def body do not leak macro vars,
    # while distinct `{% begin %}` blocks get distinct `%fresh` variable names.
    fresh_src = <<-CR
      def two_begins
        {% begin %}
          %v = 1
          %v
        {% end %}
        {% begin %}
          %v = 2
          %v
        {% end %}
      end
      CR
    fresh_res = Macros::Expander.new.expand_def_body(find_def(fresh_src, "two_begins"), "fresh.cr")
    fresh_res.ok?.should be_true
    fresh_text = fresh_res.text.not_nil!
    fresh_text.should contain "__temp_0 = 1"
    fresh_text.should contain "__temp_1 = 2"

    # `skip_file` and budget overflow fail closed inside def bodies.
    skip_src = "def bad\n  {% skip_file %}\nend"
    skip_res = Macros::Expander.new.expand_def_body(find_def(skip_src, "bad"), "skip.cr")
    skip_res.ok?.should be_false

    loop_src = "def big\n  {% for i in 0...50 %}x = {{ i }}\n{% end %}\nend"
    cap_res = Macros::Expander.new(step_limit: 20).expand_def_body(find_def(loop_src, "big"), "cap.cr")
    cap_res.ok?.should be_false
    cap_res.failure.not_nil!.message.should contain "steps"
  end
end
