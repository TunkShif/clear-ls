require "../spec_helper"

include ClearLS

require "../support/prelude"

# Specs for stage 2 of #25: a call resolving only to macros is typed by
# expanding it and typing the expansion in the caller's scope.

private def spec_def_node_in(trees : Hash(Int32, Syntax::Tree), site : Semantics::Site) : Syntax::Node?
  t = trees[site.file.value]? || return nil
  n = t.root.descendant(site.item.range.start, site.item.range.end)
  while x = n
    return x if (x.kind.method_def? || x.kind.const_assign?) && x.range == site.item.range
    n = x.parent
  end
  nil
end

private def spec_macro_node_in(trees : Hash(Int32, Syntax::Tree), site : Semantics::Site) : Syntax::Node?
  t = trees[site.file.value]? || return nil
  n = t.root.descendant(site.item.range.start, site.item.range.end)
  while x = n
    return x if x.kind.macro_def? && x.range == site.item.range
    n = x.parent
  end
  nil
end

private class SpecMacroHost < Macros::Host
  def initialize(@locals : Set(String), @flags : Set(String), @version : String?)
  end

  def local?(name : String) : Bool
    @locals.includes?(name)
  end

  def flag?(name : String) : Bool?
    @flags.includes?(name)
  end

  def crystal_version : String?
    @version
  end
end

private def spec_expander(trees : Hash(Int32, Syntax::Tree), flags : Set(String), expanded : Array(String)? = nil)
  ->(site : Semantics::Site, call : Syntax::Node, file : FileId?, locals : Set(String), ns : Semantics::TypeId) do
    expanded.try(&.<<(call.text))
    if node = spec_macro_node_in(trees, site)
      host = SpecMacroHost.new(locals, flags, "1.22.2")
      Macros::Expander.new(host).expand(node, call, file.try(&.value.to_s) || "").text
    end
  end
end

private def infer_expanding(src : String, line_of_def = 0, flags = Set(String).new) : {Types::Infer, HIR::Body, String, Types::TypeTable}
  parser = Syntax::Parser.new
  map = Semantics::DefMap.new(flags)
  prelude = parser.parse(PRELUDE)
  map.add_file(FileId.new(0), Items::Lower.lower(prelude))
  tree = parser.parse(src)
  map.add_file(FileId.new(1), Items::Lower.lower(tree))
  table = Types::TypeTable.new(map)
  defs = [] of Syntax::Node
  tree.root.walk { |n| defs << n if n.kind.method_def?; true }
  node = defs[line_of_def]
  ns = map.namespace_at(FileId.new(1), node.start_byte)
  self_t = ns == Semantics::DefMap::PROGRAM ? table.unknown : table.named(ns, map[ns].type_params.map { |p| table.type_param(p) })
  body = HIR::LowerBody.lower(node)
  ctx = Types::DefContext.new(ns, self_t, map[ns].type_params)
  inf = Types::Infer.new(body, ctx, table)
  trees = {0 => prelude, 1 => tree}
  inf.source_loader = ->(site : Semantics::Site) { spec_def_node_in(trees, site) }
  inf.summaries = Types::Summaries.new(table)
  inf.macro_expander = spec_expander(trees, flags)
  inf.file = FileId.new(1)
  {inf.with_tree(tree).run, body, src, table}
end

private def local_type(r, name : String) : String
  inf, body, _, table = r
  b = body.bindings.select(&.name.== name).last
  table.to_s(inf.binding_type(b.id))
end

private def expr_type(r, text : String) : String
  inf, body, src, table = r
  e = body.exprs.select { |x| src.byte_slice(x.range.start, x.range.size) == text }.last? || raise "no expr #{text}"
  table.to_s(inf.type_of(e.id))
end

describe "Types::Infer macro-call expansion" do
  it "types the expansion in the caller's scope" do
    src = <<-CR
      macro twice(e)
        {{e}} + {{e}}
      end
      def foo
        x = 1
        n = twice(x)
        n
      end
      CR
    local_type(infer_expanding(src), "n").should eq "Int32"

    src = src.sub("x = 1", %q(x = "a"))
    local_type(infer_expanding(src), "n").should eq "String"
  end

  it "splices a block body reading a caller local" do
    src = <<-CR
      macro run(&block)
        {{block.body}}
      end
      def foo
        users = [1]
        v = run { users.first }
        v
      end
      CR
    local_type(infer_expanding(src), "v").should eq "Int32"
  end

  it "expands splat arguments" do
    src = <<-CR
      macro arr(*a)
        [{{a.splat}}]
      end
      def foo
        v = arr(1, "a")
        v
      end
      CR
    local_type(infer_expanding(src), "v").should eq "Array(Int32 | String)"
  end

  it "expands a stdlib-shaped pp!" do
    # The real pp! calls `::print`/`::pp`; identity stubs stand in.
    src = <<-CR
      def print(x)
        x
      end
      def pp(x)
        x
      end
      macro pp!(x)
        __temp_0 = "x # => "
        ::print __temp_0
        ::pp(x)
      end
      def foo
        x = 1
        v = pp!(x)
        v
      end
      CR
    local_type(infer_expanding(src, 2), "v").should eq "Int32"
  end

  it "binds caller locals to their flow types" do
    src = <<-CR
      macro twice(e)
        {{e}} + {{e}}
      end
      def foo
        x = nil
        x = 1
        v = twice(x)
        v
      end
      CR
    local_type(infer_expanding(src), "v").should eq "Int32"
  end

  it "expands to an ivar on the caller's self" do
    src = <<-CR
      macro whoami
        @name
      end
      class Foo
        @name : String = ""
        def m
          v = whoami
          v
        end
      end
      CR
    local_type(infer_expanding(src), "v").should eq "String"
  end

  it "keeps call resolutions for hover and definition" do
    src = <<-CR
      macro twice(e)
        {{e}} + {{e}}
      end
      def foo
        x = 1
        n = twice(x)
        n
      end
      CR
    inf, body, src_text, _ = infer_expanding(src)
    e = body.exprs.find { |x| src_text.byte_slice(x.range.start, x.range.size) == "twice(x)" }.not_nil!
    res = inf.resolutions[e.id]?.not_nil!
    res.candidates.map { |c| c.match.site.item.kind }.should eq [Items::ItemKind::Macro]
  end

  it "fails closed on {% raise %}, @type, return and recursion" do
    [
      {"macro boom\n  {% raise \"x\" %}\nend", "v = boom"},
      {"macro boom\n  {{@type}}\nend", "v = boom"},
      {"macro boom\n  return 1\nend", "v = boom"},
      {"macro r(x)\n  r({{x}})\nend", "v = r(1)"},
      {"macro g(x)\n  g([{{x}}])\nend", "v = g(1)"},
    ].each do |(macro_src, call)|
      src = "#{macro_src}\ndef foo\n  #{call}\n  v\nend\n"
      local_type(infer_expanding(src), "v").should eq "?"
    end
  end

  it "expands a file-level call but not a type-body declaration macro" do
    parser = Syntax::Parser.new
    map = Semantics::DefMap.new
    prelude = parser.parse(PRELUDE)
    map.add_file(FileId.new(0), Items::Lower.lower(prelude))
    src = <<-CR
      macro decl
        1
      end
      macro topm
        1
      end
      class Foo
        decl
      end
      n = topm
      CR
    tree = parser.parse(src)
    map.add_file(FileId.new(1), Items::Lower.lower(tree))
    table = Types::TypeTable.new(map)
    body = HIR::LowerBody.lower(tree.root)
    ctx = Types::DefContext.new(Semantics::DefMap::PROGRAM, table.unknown, [] of String)
    inf = Types::Infer.new(body, ctx, table)
    fid = FileId.new(1)
    inf.type_body_ns = ->(offset : UInt32) { map.namespace_at(fid, offset) }
    inf.type_body_self = ->(offset : UInt32) do
      tns = map.namespace_at(fid, offset)
      tns == Semantics::DefMap::PROGRAM ? nil.as(Types::TyId?) : table.metaclass(table.named(tns)).as(Types::TyId?)
    end
    trees = {0 => prelude, 1 => tree}
    inf.source_loader = ->(site : Semantics::Site) { spec_def_node_in(trees, site) }
    inf.summaries = Types::Summaries.new(table)
    expanded = [] of String
    inf.macro_expander = spec_expander(trees, Set(String).new, expanded)
    inf.file = fid
    inf.with_tree(tree).run
    # `decl` inside `class Foo` is skipped (type-body call, ns != PROGRAM);
    # the top-level `n = topm` expands to `1`.
    expanded.uniq.should eq ["topm"]
    b = body.bindings.find!(&.name.== "n")
    table.to_s(inf.binding_type(b.id)).should eq "Int32"
  end
end
