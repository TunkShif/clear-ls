require "./support"
require "../../src/clear_ls/semantics/decl_host"

include ClearLS
include ClearLS::Semantics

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
      "name=hidden recv=Self vis=:private abs=true n=3 names=\"a,rest,b\" splat=1 ds=false ba=false blk=true fv=\"T,U\" anns=2 foo=1 bar=1 foo_nil=false bar_nil=false"
    )
    norm(run.call("mid")).should eq(
      "name=mid recv=Nop vis=:protected abs=false n=0 names=\"\" splat=nil ds=true ba=true blk=true fv=\"\" anns=0 foo=0 bar=0 foo_nil=true bar_nil=true"
    )
    norm(run.call("plain")).should eq(
      "name=plain recv=Nop vis=:public abs=false n=1 names=\"x\" splat=nil ds=true ba=true blk=false fv=\"\" anns=0 foo=0 bar=0 foo_nil=true bar_nil=true"
    )
    norm(run.call("star")).should eq(
      "name=star recv=Nop vis=:public abs=false n=1 names=\"xs\" splat=0 ds=true ba=true blk=false fv=\"\" anns=0 foo=0 bar=0 foo_nil=true bar_nil=true"
    )
    norm(run.call("yielder")).should eq(
      "name=yielder recv=Nop vis=:public abs=false n=0 names=\"\" splat=nil ds=true ba=true blk=true fv=\"\" anns=0 foo=0 bar=0 foo_nil=true bar_nil=true"
    )
    norm(run.call("ext")).should eq(
      "name=ext recv=Nop vis=:public abs=false n=1 names=\"external\" splat=nil ds=true ba=false blk=true fv=\"\" anns=1 foo=1 bar=0 foo_nil=false bar_nil=true"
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
    norm(hidden_res).should eq("a/a/Int32/1 b/String/true **opts blk 1 0 #{hidden.lines[0] + 1}")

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

describe "DeclHost @top_level and nested constants" do
  it "returns nested types from constants, constant, and has_constant?" do
    src = <<-CR
      module M
        alias A = Int32
        class C
        end
        enum E
          Red = 1
        end
        struct S
        end
        VAL = 5
      end
      TOP = 7
      class Later
      end
      CR
    f0, item_tree, loader = parse_decl(src)
    map = DefMap.new
    map.add_file(f0, item_tree)
    m_id = map.lookup_path("M").not_nil!
    host = DeclHost.new(map, m_id, f0, node_loader: loader)
    res = expand_decl(<<-CR, host, f0)
      macro m
        top={{@top_level}}
        here={{@type}}
        prog={{@top_level.constants.join(",")}}
        has_m={{@top_level.has_constant?(:M)}}
        has_top={{@top_level.has_constant?(:TOP)}}
        has_later={{@top_level.has_constant?(:Later)}}
        top_v={{@top_level.constant(:TOP)}}
        later={{@top_level.constant(:Later).class_name}}:{{@top_level.constant(:Later).name}}
        names={{@type.constants.join(",")}}
        has_a={{@type.has_constant?(:A)}}
        has_val={{@type.has_constant?(:VAL)}}
        has_no={{@type.has_constant?(:Missing)}}
        val={{@type.constant(:VAL)}}
        miss={{@type.constant(:Missing)}}
        a={{@type.constant(:A).class_name}}:{{@type.constant(:A).name}}
        c={{@type.constant(:C).name}}
        e={{@type.constant(:E).name}}
        s={{@type.constant(:S).name}}
        red_has={{@type.constant(:E).has_constant?(:Red)}}
        red={{@type.constant(:E).constants.join(",")}}
        red_v={{@type.constant(:E).constant(:Red)}}
      end
      CR
    norm(res).should eq(
      "top=main here=M prog=\"TOP,M,Later\" has_m=true has_top=true has_later=true top_v=7 later=TypeNode:Later " \
      "names=\"VAL,A,C,E,S\" has_a=true has_val=true has_no=false val=5 miss=nil " \
      "a=TypeNode:M::A c=M::C e=M::E s=M::S red_has=true red=\"Red\" red_v=1"
    )
  end

  it "validates reads and invalidates when a nested type appears" do
    src = <<-CR
      X = 1
      class Outer
        A = 2
        class Inner
        end
      end
      class Later
      end
      CR
    f0, item_tree, loader = parse_decl(src)
    item_tree.items.map(&.name).should eq(["X", "Outer", "Later"])
    const_x = item_tree.items[0]
    outer_item = item_tree.items[1]
    later_item = item_tree.items[2]
    const_a = outer_item.children[0]
    inner_item = outer_item.children[1]
    outer_item.children.map(&.name).should eq(["A", "Inner"])

    map = DefMap.new
    map.add_member(DefMap::PROGRAM, f0, const_x)
    outer_id = map.declare_namespace(f0, outer_item)

    host = DeclHost.new(map, outer_id, f0, node_loader: loader)
    macro_src = <<-CR
      macro m
        top={{@top_level}}
        consts={{@top_level.constants.join(",")}}
        has_x={{@top_level.has_constant?(:X)}}
        has_outer={{@top_level.has_constant?(:Outer)}}
        has_inner={{@top_level.has_constant?(:Inner)}}
        has_later={{@top_level.has_constant?(:Later)}}
        x={{@top_level.constant(:X)}}
        outer={{@top_level.constant(:Outer).name}}
        inner={{@top_level.constant(:Inner)}}
        outer_consts={{@type.constants.join(",")}}
        has_a={{@type.has_constant?(:A)}}
        has_oi={{@type.has_constant?(:Inner)}}
        a={{@type.constant(:A)}}
        oi={{@type.constant(:Inner)}}
      end
      CR
    before = expand_decl(macro_src, host, f0)
    norm(before).should eq(
      "top=main consts=\"X,Outer\" has_x=true has_outer=true has_inner=false has_later=false " \
      "x=1 outer=Outer inner=nil outer_consts=\"\" has_a=false has_oi=false a=nil oi=nil"
    )
    DeclHost.validate_reads?(host.reads, map, Set(String).new, nil, loader).should be_true

    map.add_member(outer_id, f0, const_a)
    map.declare_namespace(f0, inner_item, outer_id)
    map.declare_namespace(f0, later_item)
    DeclHost.validate_reads?(host.reads, map, Set(String).new, nil, loader).should be_false

    after_host = DeclHost.new(map, outer_id, f0, node_loader: loader)
    after = expand_decl(macro_src, after_host, f0)
    norm(after).should eq(
      "top=main consts=\"X,Outer,Later\" has_x=true has_outer=true has_inner=false has_later=true " \
      "x=1 outer=Outer inner=nil outer_consts=\"A,Inner\" has_a=true has_oi=true a=2 oi=Outer::Inner"
    )
    DeclHost.validate_reads?(after_host.reads, map, Set(String).new, nil, loader).should be_true
  end
end
