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
  include IDE::ConstantStager

  getter staged_constants : Hash({Semantics::TypeId, String}, Macros::Value) = {} of {Semantics::TypeId, String} => Macros::Value

  def initialize(@locals : Set(String), @flags : Set(String), @version : String?,
                 @table : Types::TypeTable, @scope : Types::TyId,
                 @type_ref : Proc(Types::TyId, Macros::TypeRef),
                 @resolver : Proc(String, Hash({Semantics::TypeId, String}, Macros::Value), Macros::TypeRef | Macros::Value | Syntax::Node | Nil))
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

  def at_type : Macros::Value?
    return nil if @table[@scope].kind.unknown?
    Macros::TypeNodeV.new(@type_ref.call(@scope))
  end

  def resolve_path(text : String) : Macros::TypeRef | Macros::Value | Syntax::Node | Nil
    @table[@scope].kind.unknown? ? nil : @resolver.call(text, @staged_constants)
  end
end

private def spec_expander(trees : Hash(Int32, Syntax::Tree), table : Types::TypeTable,
                          map : Semantics::DefMap, flags : Set(String), expanded : Array(String)? = nil)
  loader = ->(s : Semantics::Site) { spec_def_node_in(trees, s) }
  ->(site : Semantics::Site, call : Syntax::Node, file : FileId?, locals : Set(String), scope : Types::TyId) do
    expanded.try(&.<<(call.text))
    if node = spec_macro_node_in(trees, site)
      host = SpecMacroHost.new(locals, flags, "1.22.2", table, scope,
        ->(t : Types::TyId) { IDE::MacroTypeRef.new(table, map, loader, t).as(Macros::TypeRef) },
        ->(text : String, staged : Hash({Semantics::TypeId, String}, Macros::Value)) {
          IDE::MacroTypeRef.resolve(table, map, loader, text, scope, staged: staged).as(Macros::TypeRef | Macros::Value | Syntax::Node | Nil)
        })
      Macros::Expander.new(host).expand(node, call, file.try(&.value.to_s) || "").text
    end
  end
end

private def infer_expanding(src : String, line_of_def = 0, flags = Set(String).new, expanded : Array(String)? = nil) : {Types::Infer, HIR::Body, String, Types::TypeTable}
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
  inf.macro_expander = spec_expander(trees, table, map, flags, expanded)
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

  it "keeps the `of` type on collection literal arguments" do
    src = <<-CR
      macro id(e)
        {{e}}
      end
      def foo
        a = id([] of Int32)
        h = id({} of String => Int32)
      end
      CR
    local_type(infer_expanding(src), "a").should eq "Array(Int32)"
    local_type(infer_expanding(src), "h").should eq "Hash(String, Int32)"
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
    inf.macro_expander = spec_expander(trees, table, map, Set(String).new, expanded)
    inf.file = fid
    inf.with_tree(tree).run
    # `decl` inside `class Foo` is skipped (type-body call, ns != PROGRAM);
    # the top-level `n = topm` expands to `1`.
    expanded.uniq.should eq ["topm"]
    b = body.bindings.find!(&.name.== "n")
    table.to_s(inf.binding_type(b.id)).should eq "Int32"
  end
end

describe "Types::Infer macro expansion — TypeNode and paths (stage 3)" do
  it "expands a Slice-shaped macro via @type.name and T < ::Number" do
    src = <<-CR
      struct Pointer(T)
        def self.malloc(size : Int32) : Pointer(T)
        end
        def []=(i : Int32, v : T) : T
        end
      end
      class Slice(T)
        def self.new(pointer : Pointer(T), size : Int32, *, read_only : Bool = true) : Slice(T)
        end
        macro [](*args, read_only = false)
          {% if @type.name != "Slice(T)" && T < ::Number %}
            {{T}}.slice
          {% else %}
            %ptr = ::Pointer(typeof({{args.splat}})).malloc({{args.size}})
            {% for arg, i in args %}
              %ptr[{{i}}] = {{arg}}
            {% end %}
            ::Slice.new(%ptr, {{args.size}}, read_only: {{read_only}})
          {% end %}
        end
      end
      def foo
        v = Slice[1, 2]
        v
      end
      CR
    local_type(infer_expanding(src, 3), "v").should eq "Slice(Int32)"
  end

  it "expands a StaticArray-shaped macro to a numeric generic" do
    src = <<-CR
      struct StaticArray(T, N)
        macro [](*args)
          %sa = uninitialized ::StaticArray(typeof({{args.splat}}), {{args.size}})
          {% for arg, i in args %}
            %sa[{{i}}] = {{arg}}
          {% end %}
          %sa
        end
        def []=(i : Int32, v : T) : T
        end
      end
      def foo
        v = StaticArray[1, 2]
        v
      end
      CR
    local_type(infer_expanding(src, 1), "v").should eq "StaticArray(Int32, ?)"
  end

  it "expands a Di-shaped [] via type.is_a?(Generic) and name.resolve" do
    # Shape of omarluq/di's `macro [](type, name = nil)` (di.cr:156-167,
    # MIT): the array branch is the `type.is_a?(Generic)` one.
    src = <<-CR
      class Array(T)
        def self.new : Array(T)
        end
      end
      module Di
        macro [](type, name = nil)
          {% if type.is_a?(Generic) && type.name.resolve == Array %}
            {{type}}.new
          {% else %}
            {{type}}.new
          {% end %}
        end
      end
      class UserService
        def self.new : UserService
        end
      end
      def foo
        a = Di[UserService]
        b = Di[Array(UserService)]
      end
      CR
    r = infer_expanding(src, 2)
    local_type(r, "a").should eq "UserService"
    local_type(r, "b").should eq "Array(UserService)"
  end

  it "@type is the receiver's instance type (from_errno shape)" do
    src = <<-CR
      class Exception
      end
      module IO
        class Error < Exception
          def initialize(msg : String)
          end
          macro from_errno(msg)
            {{@type}}.new({{msg}})
          end
        end
      end
      def foo
        v = IO::Error.from_errno("x")
        v
      end
      CR
    local_type(infer_expanding(src, 1), "v").should eq "IO::Error"
  end

  it "@type is the caller's self for a bare call in an instance method" do
    src = <<-CR
      macro which
        {{@type.name}}
      end
      class Foo
        def m
          v = which
          v
        end
      end
      CR
    local_type(infer_expanding(src, 0), "v").should eq "Foo.class"
  end

  it "@type is the program for a bare call in a top-level def" do
    src = <<-CR
      macro which
        {{@type.has_method?(:foo)}}
      end
      def foo
        v = which
        v
      end
      CR
    local_type(infer_expanding(src), "v").should eq "Bool"
  end

  it "supports @type.methods, has_method?, constants and subclasses" do
    src = <<-CR
      class Base
        def m1; end
        def m2; end
        X = 5
        macro check
          {{@type.methods.map(&.name).size}} + {{@type.constant(:X)}}
        end
        macro has
          {{@type.has_method?(:m1)}}
        end
        macro subs
          {{@type.subclasses.map(&.name).size}}
        end
      end
      class Sub < Base; end
      def foo
        a = Base.check
        b = Base.has
        c = Base.subs
      end
      CR
    r = infer_expanding(src, 2)
    local_type(r, "a").should eq "Int32"
    local_type(r, "b").should eq "Bool"
    local_type(r, "c").should eq "Int32"
  end

  it "supports annotation(T)[](:name)" do
    src = <<-CR
      annotation Ann; end
      @[Ann(1, k: 2)]
      class Foo
        macro read
          {{@type.annotation(Ann)[:k]}}
        end
      end
      def foo
        v = Foo.read
        v
      end
      CR
    local_type(infer_expanding(src, 0), "v").should eq "Int32"
  end

  it "resolves paths in the expansion scope, not the macro's owner" do
    src = <<-CR
      class C
        def self.new : C
        end
      end
      module A
        class C
          def self.new : A::C
          end
        end
        macro m
          {{C}}.new
        end
      end
      class B
        include A
        class C
          def self.new : B::C
          end
        end
      end
      def foo
        v = B.m
        v
      end
      CR
    local_type(infer_expanding(src, 3), "v").should eq "B::C"
  end

  it "fails closed on unsupported TypeNode members" do
    src = <<-CR
      class Foo
        macro ivs
          {{@type.instance_vars.size}}
        end
      end
      def foo
        v = Foo.ivs
        v
      end
      CR
    local_type(infer_expanding(src, 0), "v").should eq "?"
  end

  it "type_vars fails on a numeric generic arg" do
    src = <<-CR
      struct StaticArray(T, N)
        macro tv
          {{@type.type_vars.size}}
        end
      end
      class Slice(T)
        macro tv
          {{@type.type_vars.size}}
        end
      end
      def foo
        a = StaticArray(Int32, 2).tv
        b = Slice(Int32).tv
      end
      CR
    r = infer_expanding(src, 0)
    local_type(r, "a").should eq "?"
    local_type(r, "b").should eq "Int32"
  end

  it "comparisons fail on non-named types" do
    src = <<-CR
      macro cmp(t)
        {{t.resolve < Number}}
      end
      def foo
        a = cmp(Int32)
        b = cmp(Int32 | Nil)
      end
      CR
    r = infer_expanding(src)
    local_type(r, "a").should eq "Bool"
    local_type(r, "b").should eq "?"
  end

  it "has_method?/has_constant?/constant fail on non-name args" do
    src = <<-CR
      class Foo
        X = 1
        macro h
          {{@type.has_method?(1)}}
        end
        macro hc
          {{@type.has_constant?(1)}}
        end
        macro c
          {{@type.constant(1)}}
        end
      end
      def foo
        a = Foo.h
        b = Foo.hc
        c = Foo.c
      end
      CR
    r = infer_expanding(src)
    local_type(r, "a").should eq "?"
    local_type(r, "b").should eq "?"
    local_type(r, "c").should eq "?"
  end

  it "ancestors/superclass fail without a DefMap type" do
    src = <<-CR
      macro anc(t)
        {{t.resolve.ancestors.size}}
      end
      macro sup(t)
        {{t.resolve.superclass}}
      end
      def foo
        a = anc(Int32 | Nil)
        b = sup(Int32 | Nil)
      end
      CR
    r = infer_expanding(src)
    local_type(r, "a").should eq "?"
    local_type(r, "b").should eq "?"
  end

  it "annotation/annotations fail on non-TypeNode args" do
    src = <<-CR
      annotation Ann; end
      @[Ann(1)]
      class Foo
        macro a1
          {{@type.annotation(1)}}
        end
        macro a2
          {{@type.annotations(1).size}}
        end
        macro ok
          {{@type.annotation(Ann)[0]}}
        end
      end
      def foo
        a = Foo.a1
        b = Foo.a2
        c = Foo.ok
      end
      CR
    r = infer_expanding(src)
    local_type(r, "a").should eq "?"
    local_type(r, "b").should eq "?"
    local_type(r, "c").should eq "Int32"
  end

  it "resolve fails on partially unresolved generics" do
    src = <<-CR
      class Array(T)
        def self.new : Array(T)
        end
      end
      macro m(t)
        {{t.resolve}}.new
      end
      def foo
        a = m(Array(Int32))
        b = m(Array(Missing))
      end
      CR
    r = infer_expanding(src, 1)
    local_type(r, "a").should eq "Array(Int32)"
    local_type(r, "b").should eq "?"
  end

  it "does not expand when the receiver type is unknown" do
    expanded = [] of String
    src = <<-CR
      macro m
        {{@type.has_method?(:foo)}}
      end
      def foo(u : Missing)
        v = u.m
        v
      end
      CR
    r = infer_expanding(src, 0, Set(String).new, expanded)
    expanded.should be_empty
  end

  it "expands a macro with &block both with and without a block" do
    src = <<-CR
      module Q
        macro m6(*deps, &block)
          {{deps.size}}
        end
      end
      def foo
        a = Q.m6(1, 2)
        b = Q.m6(1, 2) { }
      end
      CR
    r = infer_expanding(src)
    local_type(r, "a").should eq "Int32"
    local_type(r, "b").should eq "Int32"
  end
end

private def infer_expanding_files(files : Hash(Int32, String), target_file : Int32, line_of_def = 0) : {Types::Infer, HIR::Body, String, Types::TypeTable}
  parser = Syntax::Parser.new
  map = Semantics::DefMap.new
  prelude = parser.parse(PRELUDE)
  map.add_file(FileId.new(0), Items::Lower.lower(prelude))
  trees = {0 => prelude}
  files.each do |id, src|
    tree = parser.parse(src)
    map.add_file(FileId.new(id.to_u32), Items::Lower.lower(tree))
    trees[id] = tree
  end
  target_tree = trees[target_file]
  target_src = files[target_file]
  table = Types::TypeTable.new(map)
  defs = [] of Syntax::Node
  target_tree.root.walk { |n| defs << n if n.kind.method_def?; true }
  node = defs[line_of_def]
  ns = map.namespace_at(FileId.new(target_file.to_u32), node.start_byte)
  self_t = ns == Semantics::DefMap::PROGRAM ? table.unknown : table.named(ns, map[ns].type_params.map { |p| table.type_param(p) })
  body = HIR::LowerBody.lower(node)
  ctx = Types::DefContext.new(ns, self_t, map[ns].type_params)
  inf = Types::Infer.new(body, ctx, table)
  inf.source_loader = ->(site : Semantics::Site) { spec_def_node_in(trees, site) }
  inf.summaries = Types::Summaries.new(table)
  inf.macro_expander = spec_expander(trees, table, map, Set(String).new)
  inf.file = FileId.new(target_file.to_u32)
  {inf.with_tree(target_tree).run, body, target_src, table}
end

describe "Types::Infer private macro visibility" do
  it "resolves a top-level private macro in the same file but not in another file" do
    files = {
      1 => <<-CR,
        private macro test
          "from_file_1"
        end
        def in_file_1
          v = test
          v
        end
        CR
      2 => <<-CR,
        def in_file_2
          v = test
          v
        end
        CR
    }
    r1 = infer_expanding_files(files, 1)
    local_type(r1, "v").should eq "String"

    r2 = infer_expanding_files(files, 2)
    local_type(r2, "v").should eq "?"
    inf2, body2, src2, _ = r2
    call = body2.exprs.find { |x| src2.byte_slice(x.range.start, x.range.size) == "test" }.not_nil!
    inf2.resolve_call(call).kind.should eq Types::ResolutionKind::Unresolved
  end

  it "does not let another file's top-level private macro shadow an included macro" do
    files = {
      1 => <<-CR,
        module Helpers
          macro test
            123
          end
        end
        include Helpers
        private macro test
          "private_shadow"
        end
        def in_file_1
          v = test
          v
        end
        CR
      2 => <<-CR,
        def in_file_2
          v = test
          v
        end
        CR
    }
    local_type(infer_expanding_files(files, 1), "v").should eq "String"
    local_type(infer_expanding_files(files, 2), "v").should eq "Int32"
  end

  it "allows type-member private macros across reopened files, but rejects explicit receivers" do
    files = {
      1 => <<-CR,
        module Q
          private macro secret
            42
          end
          macro pub_val
            "ok"
          end
        end
        class C
          private macro inst_secret
            99
          end
          def same_inst
            v = inst_secret
            v
          end
        end
        def same_mod
          a = Q.secret
          b = Q.pub_val
        end
        CR
      2 => <<-CR,
        class C
          def other_inst
            v = inst_secret
            v
          end
        end
        def other_mod
          a = Q.secret
          b = Q.pub_val
        end
        CR
    }
    local_type(infer_expanding_files(files, 1, 0), "v").should eq "Int32"
    r1_mod = infer_expanding_files(files, 1, 1)
    local_type(r1_mod, "a").should eq "?"
    local_type(r1_mod, "b").should eq "String"

    # Reopened class in another file still sees its own private macro.
    r2_inst = infer_expanding_files(files, 2, 0)
    local_type(r2_inst, "v").should eq "Int32"

    r2_mod = infer_expanding_files(files, 2, 1)
    local_type(r2_mod, "a").should eq "?"
    local_type(r2_mod, "b").should eq "String"
  end
end

describe "Types::Summaries expansion file key" do
  it "does not collide when two files expand one public wrapper to different private macros" do
    files = {
      1 => <<-CR,
        private macro hidden
          1
        end
        macro wrapper
          hidden
        end
        def use1
          v = wrapper
          v
        end
        CR
      2 => <<-CR,
        private macro hidden
          "s"
        end
        def use2
          v = wrapper
          v
        end
        CR
    }
    parser = Syntax::Parser.new
    map = Semantics::DefMap.new
    prelude = parser.parse(PRELUDE)
    map.add_file(FileId.new(0), Items::Lower.lower(prelude))
    trees = {0 => prelude}
    files.each do |id, src|
      tree = parser.parse(src)
      map.add_file(FileId.new(id.to_u32), Items::Lower.lower(tree))
      trees[id] = tree
    end
    table = Types::TypeTable.new(map)
    summaries = Types::Summaries.new(table)
    run = ->(target : Int32) do
      target_tree = trees[target]
      defs = [] of Syntax::Node
      target_tree.root.walk { |n| defs << n if n.kind.method_def?; true }
      node = defs[0]
      ns = map.namespace_at(FileId.new(target.to_u32), node.start_byte)
      self_t = ns == Semantics::DefMap::PROGRAM ? table.unknown : table.named(ns)
      body = HIR::LowerBody.lower(node)
      ctx = Types::DefContext.new(ns, self_t, map[ns].type_params)
      inf = Types::Infer.new(body, ctx, table)
      inf.source_loader = ->(site : Semantics::Site) { spec_def_node_in(trees, site) }
      inf.summaries = summaries
      inf.macro_expander = spec_expander(trees, table, map, Set(String).new)
      inf.file = FileId.new(target.to_u32)
      inf.with_tree(target_tree).run
      b = body.bindings.select(&.name.== "v").last
      table.to_s(inf.binding_type(b.id))
    end

    run.call(1).should eq "Int32"
    run.call(2).should eq "String"
    run.call(1).should eq "Int32"
  end
end

# Declaration-time constant accumulation visible to expression macros (#32).
describe "IDE::MacroTypeRef declaration-time constant accumulation" do
  it "reads accumulated DefMap#constant_values, rebinds DeclTypeRef, and isolates expression-time mutations" do
    src = <<-CR
      class Box
        COLUMNS = [] of Nil
        TYPES = [] of Nil

        macro emit_col_value
          {% if COLUMNS.empty? %}
            nil
          {% else %}
            {{ COLUMNS[0][:val] }}
          {% end %}
        end

        macro emit_via_const_call
          {{ @type.constant(:COLUMNS)[0][:val] }}
        end

        macro inspect_rebound_type
          {% t = TYPES[0] %}
          {% if !t.nilable? && t.name == "Int32" %}
            {{ t.constant(:TAG) }}
          {% else %}
            nil
          {% end %}
        end

        macro mutate_locally
          {% COLUMNS << {val: 99} %}
          {% if COLUMNS.size == 2 %}
            "two"
          {% else %}
            1
          {% end %}
        end

        def read_path
          v = emit_col_value
          v
        end

        def read_const_call
          v = emit_via_const_call
          v
        end

        def read_rebound
          v = inspect_rebound_type
          v
        end

        def mutate_then_read
          a = mutate_locally
          b = mutate_locally
          {a, b}
        end
      end

      class Int32
        TAG = "ok"
      end
      CR

    parser = Syntax::Parser.new
    map = Semantics::DefMap.new
    prelude = parser.parse(PRELUDE)
    map.add_file(FileId.new(0), Items::Lower.lower(prelude))
    tree = parser.parse(src)
    map.add_file(FileId.new(1), Items::Lower.lower(tree))
    trees = {0 => prelude, 1 => tree}

    box_id = map.lookup_path("Box").not_nil!
    int32_id = map.lookup_path("Int32").not_nil!
    dummy_host = Semantics::DeclHost.new(map, box_id, FileId.new(1))
    map.constant_values[{box_id, "COLUMNS"}] = Macros::ArrV.new([
      Macros::NTupV.new([Macros::NamedV.new("val", Macros::StrV.new("hello"))]).as(Macros::Value),
    ], Macros::NilV.new)
    map.constant_values[{box_id, "TYPES"}] = Macros::ArrV.new([
      Macros::TypeNodeV.new(Semantics::DeclTypeRef.new(map, int32_id, false, dummy_host)).as(Macros::Value),
    ], Macros::NilV.new)

    infer_def = ->(idx : Int32) do
      table = Types::TypeTable.new(map)
      defs = [] of Syntax::Node
      tree.root.walk { |n| defs << n if n.kind.method_def?; true }
      node = defs[idx]
      ns = map.namespace_at(FileId.new(1), node.start_byte)
      self_t = table.named(ns)
      body = HIR::LowerBody.lower(node)
      ctx = Types::DefContext.new(ns, self_t, map[ns].type_params)
      inf = Types::Infer.new(body, ctx, table)
      inf.macro_expander = spec_expander(trees, table, map, Set(String).new)
      inf.file = FileId.new(1)
      inf.with_tree(tree).run
      {inf, body, table}
    end

    inf0, body0, t0 = infer_def.call(0)
    t0.to_s(inf0.binding_type(body0.bindings.select(&.name.== "v").last.id)).should eq "String"

    inf1, body1, t1 = infer_def.call(1)
    t1.to_s(inf1.binding_type(body1.bindings.select(&.name.== "v").last.id)).should eq "String"

    inf2, body2, t2 = infer_def.call(2)
    t2.to_s(inf2.binding_type(body2.bindings.select(&.name.== "v").last.id)).should eq "String"

    # Mutating inside one expression macro must keep its mutation within that single expansion
    # without leaking into subsequent calls or into DefMap#constant_values:
    inf3, body3, t3 = infer_def.call(3)
    t3.to_s(inf3.binding_type(body3.bindings.select(&.name.== "a").last.id)).should eq "String"
    t3.to_s(inf3.binding_type(body3.bindings.select(&.name.== "b").last.id)).should eq "String"
    map.constant_values[{box_id, "COLUMNS"}].as(Macros::ArrV).elems.size.should eq 1
  end

  # Composite TypeRef rebinding (#33).
  it "rebinds UnionTypeRef without ancestor merging and instantiated DeclTypeRef with args" do
    src = <<-CR
      class Parent; end
      class Child1 < Parent; end
      class Child2 < Parent; end

      class Box
        STORED = [] of Nil

        macro check_stored
          {% u_pair = STORED[0] %}
          {% u_nil = STORED[1] %}
          {% g_arr = STORED[2] %}
          {% if u_pair.union? && u_pair.union_types.size == 2 && !u_pair.nilable? &&
                u_nil.union? && u_nil.nilable? &&
                g_arr < Array && g_arr.type_vars.first == String &&
                Nil.nilable? && Value.nilable? && Object.nilable? && !Int32.nilable? &&
                Int32.union_types.size == 1 && Int32.union_types.first == Int32 %}
            "all_ok"
          {% else %}
            1
          {% end %}
        end

        def test_rebind
          v = check_stored
          v
        end
      end
      CR

    parser = Syntax::Parser.new
    map = Semantics::DefMap.new
    prelude = parser.parse(PRELUDE)
    map.add_file(FileId.new(0), Items::Lower.lower(prelude))
    tree = parser.parse(src)
    map.add_file(FileId.new(1), Items::Lower.lower(tree))
    trees = {0 => prelude, 1 => tree}

    box_id = map.lookup_path("Box").not_nil!
    c1_id = map.lookup_path("Child1").not_nil!
    c2_id = map.lookup_path("Child2").not_nil!
    int32_id = map.lookup_path("Int32").not_nil!
    nil_id = map.lookup_path("Nil").not_nil!
    arr_id = map.lookup_path("Array").not_nil!
    str_id = map.lookup_path("String").not_nil!

    dummy_host = Semantics::DeclHost.new(map, box_id, FileId.new(1))
    u_pair = Semantics::UnionTypeRef.new(map, [
      Semantics::DeclTypeRef.new(map, c1_id, false, dummy_host).as(Macros::TypeRef),
      Semantics::DeclTypeRef.new(map, c2_id, false, dummy_host).as(Macros::TypeRef),
    ], false, dummy_host)
    u_nil = Semantics::UnionTypeRef.new(map, [
      Semantics::DeclTypeRef.new(map, int32_id, false, dummy_host).as(Macros::TypeRef),
      Semantics::DeclTypeRef.new(map, nil_id, false, dummy_host).as(Macros::TypeRef),
    ], false, dummy_host)
    g_arr = Semantics::DeclTypeRef.new(map, arr_id, false, dummy_host, [
      Semantics::DeclTypeRef.new(map, str_id, false, dummy_host).as(Macros::TypeRef),
    ])

    map.constant_values[{box_id, "STORED"}] = Macros::ArrV.new([
      Macros::TypeNodeV.new(u_pair).as(Macros::Value),
      Macros::TypeNodeV.new(u_nil).as(Macros::Value),
      Macros::TypeNodeV.new(g_arr).as(Macros::Value),
    ], Macros::NilV.new)

    table = Types::TypeTable.new(map)
    node = tree.root.descendant(src.byte_index("def test_rebind").not_nil!.to_u32, src.byte_index("def test_rebind").not_nil!.to_u32 + 1).not_nil!
    while !node.kind.method_def?
      node = node.parent.not_nil!
    end
    body = HIR::LowerBody.lower(node)
    ctx = Types::DefContext.new(box_id, table.named(box_id), map[box_id].type_params)
    inf = Types::Infer.new(body, ctx, table)
    inf.macro_expander = spec_expander(trees, table, map, Set(String).new)
    inf.file = FileId.new(1)
    inf.with_tree(tree).run
    table.to_s(inf.binding_type(body.bindings.select(&.name.== "v").last.id)).should eq "String"
  end

  it "preserves constant declaration file and line metadata in IDE::MacroTypeRef" do
    # #56: MacroTypeRef.stage_constant resolves __FILE__/__DIR__/__LINE__ at the constant site.
    vfs = ClearLS::VFS.new
    pre = vfs.open("file:///prelude.cr", PRELUDE, 1_i64)
    defs = vfs.open("file:///proj/defs.cr", <<-CR, 1_i64)
      # line 1
      class Cfg
        PATHS = [__DIR__, __FILE__]
        LINE_NO = __LINE__
      end
      CR
    caller = vfs.open("file:///proj/caller.cr", <<-CR, 1_i64)
      macro read_cfg
        {% if Cfg::PATHS[0] == "/proj" && Cfg::PATHS[1] == "/proj/defs.cr" && Cfg::LINE_NO == 4 %}
          "ok"
        {% else %}
          0
        {% end %}
      end

      def check
        v = read_cfg
        v
      end
      CR
    map = Semantics::DefMap.new
    map.add_file(pre.id, Items::Lower.lower(pre.tree))
    map.add_file(defs.id, Items::Lower.lower(defs.tree))
    map.add_file(caller.id, Items::Lower.lower(caller.tree))
    typing = IDE::Typing.new(map, vfs)
    bodies = IDE::Bodies.new(caller)
    body, res = typing.infer_at(caller, bodies, caller.text.index!("v = read_cfg").not_nil!.to_u32).not_nil!
    v_binding = body.bindings.find(&.name.== "v").not_nil!
    typing.table.to_s(res.binding_type(v_binding.id)).should eq "String"
  end
end
