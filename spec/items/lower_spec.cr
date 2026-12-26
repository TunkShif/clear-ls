require "../spec_helper"

include ClearLS
include ClearLS::Items

private def items_of(src : String) : ItemTree
  Lower.lower(Syntax::Parser.new.parse(src))
end

private def dump(src : String) : String
  tree = Syntax::Parser.new.parse(src)
  String.build { |io| Dump.dump(Lower.lower(tree), tree.line_index, io) }
end

private def find(tree : ItemTree, name : String) : Item
  found = nil
  tree.each_item { |i| found ||= i if i.name == name }
  found || raise "no item #{name}"
end

describe Lower do
  it "keeps a standalone splice in a flag branch with an unrelated later parse error" do
    src = <<-CR
      {% if flag?(:demo) %}
        {{ "def ok; end".id }}
        def broken(
      {% end %}
      CR
    tree = items_of(src)
    tree.inline_macros.map(&.kind).should eq [InlineKind::Expression]
    inline = tree.inline_macros.first
    Cond.all(inline.conditions, Set{"demo"}).should be_true
    Cond.all(inline.conditions, Set(String).new).should be_false
    src.byte_slice(inline.range.start, inline.range.size).should eq %({{ "def ok; end".id }})
  end

  it "does not record a recovered def name as a standalone splice in a flag branch" do
    ["", "(x)", "_custom"].each do |suffix|
      src = <<-CR
        {% if flag?(:demo) %}
          def {{name.id}}#{suffix}
          end
          {{ "def ok; end".id }}
        {% end %}
        CR
      tree = items_of(src)
      tree.inline_macros.map(&.kind).should eq [InlineKind::Expression]
      range = tree.inline_macros.first.range
      src.byte_slice(range.start, range.size).should eq %({{ "def ok; end".id }})
    end
  end

  it "stores type-body include and extend with path, range, guard, and order" do
    t = items_of(<<-CR)
      class C
        {% if flag?(:linux) %}
          include A
        {% else %}
          extend B
        {% end %}
      end
      CR
    c = find(t, "C")
    c.includes.should eq ["A"]
    c.extends.should eq ["B"]
    c.include_orders.should eq [c.mixins[0].order]
    c.extend_orders.should eq [c.mixins[1].order]
    c.mixins.map(&.path).should eq ["A", "B"]
    c.mixins.map(&.extend).should eq [false, true]
    c.mixins[0].conditions.map(&.to_s).should eq ["flag?(:linux)"]
    c.mixins[1].conditions.map(&.to_s).should eq ["!flag?(:linux)"]
    c.range.covers?(c.mixins[0].range).should be_true
    c.range.covers?(c.mixins[1].range).should be_true
    (c.mixins[0].range == c.mixins[1].range).should be_false
  end

  it "lowers type-body fragments when owner_kind is set and drops them at the top level" do
    src = <<-CR
      @x : Int32 = 1
      @@c : String
      def f
        @y = 2
      end
      def initialize(@z : Bool)
      end
      forward_missing_to @inner
      getter name : String
      include M
      Red
      CR
    typed = Lower.lower(Syntax::Parser.new.parse(src), ItemKind::Class)
    find(typed, "@x").detail.should eq "Int32"
    find(typed, "@@c").kind.should eq ItemKind::ClassVar
    find(typed, "@@c").detail.should eq "String"
    find(typed, "@y").origin.should eq Origin::Assigned
    find(typed, "@y").detail.should eq "2"
    find(typed, "@z").origin.should eq Origin::Param
    find(typed, "@z").detail.should eq ": Bool"
    find(typed, "method_missing").detail.should eq "@inner"
    find(typed, "@name").kind.should eq ItemKind::InstanceVar
    typed.mixins.map(&.path).should eq ["M"]

    top = Lower.lower(Syntax::Parser.new.parse(src))
    names = [] of String
    top.each_item { |i| names << i.name }
    names.should_not contain "@x"
    names.should_not contain "@@c"
    names.should_not contain "@y"
    names.should_not contain "@z"
    names.should_not contain "method_missing"
    names.should_not contain "@name"
    top.mixins.map(&.path).should eq ["M"]

    enum_frag = Lower.lower(Syntax::Parser.new.parse("Red\nGreen = 2\n"), ItemKind::Enum)
    enum_frag.items.map(&.name).should eq ["Red", "Green"]
    Lower.lower(Syntax::Parser.new.parse("Red\n")).items.should be_empty
  end

  it "guards the rest of a file with the negated `skip_file` condition" do
    flags = Set{"linux", "unix", "x86_64"}
    t = items_of(<<-CR)
      class Before; end
      {% skip_file unless flag?(:unix) %}
      class A; end
      {% skip_file if flag?(:win32) %}
      class B; end
      {% unless flag?(:without_iconv) %}
        {% skip_file %}
      {% end %}
      class Stub; end
      CR
    Cond.all(find(t, "Before").conditions, flags).should be_true
    Cond.all(find(t, "A").conditions, flags).should be_true
    Cond.all(find(t, "B").conditions, flags).should be_true
    # Linux has no `without_iconv`: the stub file's rest is skipped.
    Cond.all(find(t, "Stub").conditions, flags).should be_false
    Cond.all(find(t, "Stub").conditions, flags | Set{"without_iconv"}).should be_true
  end

  it "ends the file at an unconditional `skip_file`, keeps it for an unknown condition" do
    t = items_of("class A; end\n{% skip_file %}\nclass B; end\n")
    expect_raises(Exception, /no item B/) { find(t, "B") }
    t = items_of("{% skip_file if compare_versions(X, \"1.0\") > 0 %}\nclass C; end\n")
    Cond.all(find(t, "C").conditions, Set{"linux"}).should be_nil
  end

  it "lowers nested namespaces with paths, generics, and superclasses" do
    t = items_of(<<-CR)
      module Outer::Inner
        abstract class Base(K, *V) < ::Parent(K)
        end
        struct Point; end
      end
      CR
    mod = t.items[0]
    mod.kind.should eq ItemKind::Module
    mod.name.should eq "Inner"
    mod.header.not_nil!.path.should eq ["Outer", "Inner"]
    base = mod.children[0]
    h = base.header.not_nil!
    {h.type_params, h.splat_index, h.superclass, h.is_abstract}.should eq({["K", "V"], 1, "::Parent(K)", true})
    mod.children[1].kind.should eq ItemKind::Struct
  end

  it "keeps full signatures" do
    t = items_of(<<-CR)
      class A
        def self.make(ext int : Int32, *rest, named : String = "x", **opts, &block : -> Nil) : A forall T
        end
      end
      CR
    d = find(t, "make")
    s = d.signature.not_nil!
    s.receiver.should eq "self"
    s.return_type.should eq "A"
    s.free_vars.should eq ["T"]
    s.params.map(&.kind).should eq [ParamKind::Positional, ParamKind::Splat, ParamKind::Positional, ParamKind::DoubleSplat, ParamKind::Block]
    s.params[0].call_name.should eq "ext"
    s.params[0].name.should eq "int"
    s.params[2].default.should eq %("x")
    s.to_s.should eq %((ext int : Int32, *rest, named : String = "x", **opts, &block : -> Nil) : A forall T)
  end

  it "tracks visibility, annotations, and doc comments" do
    t = items_of(<<-CR)
      class A
        # Doc line one
        # line two
        @[Deprecated]
        private def a; end

        # detached

        protected def b; end
      end
      CR
    a = find(t, "a")
    a.visibility.should eq Visibility::Private
    a.annotations.should eq ["Deprecated"]
    a.doc.should eq "Doc line one\nline two"
    b = find(t, "b")
    b.visibility.should eq Visibility::Protected
    b.doc.should be_nil
  end

  it "lowers enums, constants, aliases, includes, and ivars" do
    t = items_of(<<-CR)
      module M
        include Comparable(M)
        extend self
        X = 1
        alias Cb = Int32 -> Nil
        enum Color : UInt8
          Red = 1
          Green
        end
        class C
          @x : Int32
          @@count = 0
        end
      end
      CR
    m = t.items[0]
    m.includes.should eq ["Comparable(M)"]
    m.extends.should eq ["self"]
    find(t, "X").detail.should eq "1"
    find(t, "Cb").kind.should eq ItemKind::Alias
    color = find(t, "Color")
    color.header.not_nil!.base_type.should eq "UInt8"
    color.children.map(&.name).should eq ["Red", "Green", "red?", "green?"]
    find(t, "@x").kind.should eq ItemKind::InstanceVar
  end

  it "adds the enum member predicates the compiler defines" do
    t = items_of(<<-CR)
      @[Flags]
      # perms
      enum Perm
        Read
        All
      end

      enum Color
        HTTPServer = 3
        All
      end
      CR
    preds = ->(name : String) { find(t, name).children.select(&.kind.def?) }
    # At the member's name, like the compiler's location; `Bool`.
    red = preds.call("Color").first
    {red.name, red.origin, red.signature.not_nil!.return_type}.should eq({"http_server?", Origin::Macro, "Bool"})
    red.name_range.should eq find(t, "HTTPServer").name_range
    preds.call("Color").map(&.name).should eq ["http_server?", "all?"]
    # `@[Flags]`: `none?`, never `all?`.
    preds.call("Perm").map(&.name).should eq ["read?", "none?"]
  end

  it "lowers lib declarations" do
    dump(<<-CR).should eq <<-OUT
      lib LibC
        alias Char = UInt8
        type Handle = Void*
        struct S
          a, b : Int32
        end
        union U
          f : Float64
        end
        fun printf(fmt : Char*, ...) : Int32
        fun my_puts = puts(Char*) : Int32
        $errno : Int32
      end
      CR
      lib LibC @0:4
        alias Char : UInt8 @1:8
        typedef Handle : Void* @2:7
        cstruct S @3:9
          cfield a : Int32 @4:4
          cfield b : Int32 @4:7
        cunion U @6:8
          cfield f : Float64 @7:4
        fun printf(fmt : Char*, ...) : Int32 @9:6
        fun my_puts = puts(Char*) : Int32 @10:6
        cvar errno : Int32 @11:3

      OUT
  end

  it "synthesises accessors from getter/property macros" do
    dump(<<-CR).should eq <<-OUT
      class A
        getter x : Int32, y = 0
        property? ok : Bool
        class_getter count = 0
        getter! z : String
      end
      CR
      class A @0:6
        def x() : Int32 @1:9 [macro]
        instancevar @x : Int32 @1:9 [macro]
        def y() @1:20 [macro]
        instancevar @y : 0 @1:20 [macro]
        def ok?() : Bool @2:12 [macro]
        def ok=(ok : Bool) @2:12 [macro]
        instancevar @ok : Bool @2:12 [macro]
        def self.count() @3:15 [macro]
        classvar @@count : 0 @3:15 [macro]
        def z() : String @4:10 [macro]
        def z?() : String? @4:10 [macro]
        instancevar @z : String? @4:10 [macro]

      OUT
  end

  it "makes bang accessor fallback ivar and cvar details nilable without duplicating ?" do
    t = items_of(<<-CR)
      class A
        getter! x : Int32
        property! y : String
        class_getter! z : Int32
        class_property! w : Bool?
        getter! already : Int32?
        getter! untyped
      end
      CR
    a = find(t, "A")
    find(t, "@x").detail.should eq "Int32?"
    find(t, "@y").detail.should eq "String?"
    find(t, "@@z").detail.should eq "Int32?"
    find(t, "@@w").detail.should eq "Bool?"
    find(t, "@already").detail.should eq "Int32?"
    find(t, "@untyped").detail.should be_nil
    a.children.find! { |i| i.name == "already?" }.signature.not_nil!.return_type.should eq "Int32?"
    a.children.find! { |i| i.name == "x?" }.signature.not_nil!.return_type.should eq "Int32?"
  end

  it "marks plain no-block accessors and forward_missing_to as built-in" do
    t = items_of(<<-CR)
      class A
        getter a : Int32
        setter b : Int32
        property c : Int32
        getter? d : Bool
        property? e : Bool
        class_getter f : Int32
        class_setter g : Int32
        class_property h : Int32
        class_getter? i : Bool
        class_property? j : Bool
        forward_missing_to @inner
      end
      CR
    a = find(t, "A")
    a.macro_calls.size.should eq 11
    a.macro_calls.all?(&.builtin).should be_true
    a.macro_calls.none?(&.has_block).should be_true
    find(t, "a").origin.should eq Origin::Macro
    find(t, "b=").origin.should eq Origin::Macro
    find(t, "c").origin.should eq Origin::Macro
    find(t, "c=").origin.should eq Origin::Macro
    find(t, "d?").origin.should eq Origin::Macro
    find(t, "e?").origin.should eq Origin::Macro
    find(t, "e=").origin.should eq Origin::Macro
    find(t, "f").signature.not_nil!.receiver.should eq "self"
    find(t, "g=").signature.not_nil!.receiver.should eq "self"
    find(t, "h").signature.not_nil!.receiver.should eq "self"
    find(t, "i?").signature.not_nil!.receiver.should eq "self"
    find(t, "j?").signature.not_nil!.receiver.should eq "self"
    mm = find(t, "method_missing")
    mm.kind.should eq ItemKind::Macro
    mm.detail.should eq "@inner"
  end

  it "synthesises record structs" do
    t = items_of("record Point, x : Int32, y = 0")
    rec = t.items[0]
    rec.kind.should eq ItemKind::Struct
    rec.origin.should eq Origin::Macro
    rec.children.select(&.kind.def?).map(&.name).should eq ["initialize", "x", "y"]
    rec.children[0].signature.not_nil!.to_s.should eq "(x : Int32, y = 0)"
    rec.children.find { |i| i.name == "@y" }.not_nil!.initializer?.should be_true
    rec.children.find { |i| i.name == "@x" }.not_nil!.initializer?.should be_false
  end

  it "marks value-text details on accessor defaults" do
    t = items_of("class A\n  getter items = [1, 2]\n  getter x : Int32 = 0\nend")
    a = t.items[0]
    a.children.find { |i| i.name == "@items" }.not_nil!.initializer?.should be_true
    a.children.find { |i| i.name == "@x" }.not_nil!.initializer?.should be_false
  end

  it "lowers declarations inside macro conditionals with conditions" do
    t = items_of(<<-CR)
      {% if flag?(:win32) %}
        require "./win"
        class W; end
      {% elsif flag?(:linux) && !flag?(:musl) %}
        class L; end
      {% else %}
        class O; end
      {% end %}
      class C
        {% unless flag?(:x) %}
          def m; end
        {% end %}
      end
      CR
    linux = Items.flags_for_triple("x86_64-unknown-linux-gnu")
    win = Items.flags_for_triple("x86_64-pc-windows-msvc")
    visible = ->(name : String, flags : Set(String)) { Cond.all(find(t, name).conditions, flags) }
    visible.call("W", linux).should be_false
    visible.call("W", win).should be_true
    visible.call("L", linux).should be_true
    visible.call("O", linux).should be_false
    visible.call("m", linux).should be_true
    t.requires[0].path.should eq "./win"
    Cond.all(t.requires[0].conditions, win).should be_true
  end

  it "treats non-flag conditions as unknown" do
    t = items_of(%({% if compare_versions(Crystal::VERSION, "1.0.0") > 0 %}\nclass V; end\n{% end %}))
    Cond.all(find(t, "V").conditions, Set{"linux"}).should be_nil
  end

  it "lowers declarations inside `{% begin %}`, with their doc" do
    t = items_of(<<-CR)
      class F
        {% begin %}
          # Reads it.
          def self.read(name : String) : String
          end
        {% end %}
      end
      CR
    d = find(t, "read")
    d.doc.should eq "Reads it."
    d.signature.not_nil!.receiver.should eq "self"
    d.conditions.should be_empty
  end

  it "keeps a def whose params hold a nested `{% if %}`" do
    linux = Items.flags_for_triple("x86_64-unknown-linux-gnu")
    t = items_of(<<-CR)
      class F
        {% begin %}
          def self.read(a : String, {% if compare_versions(Crystal::VERSION, "1.5.0") >= 0 %} @[Deprecated] {% end %} b = nil) : String
          end
        {% end %}
        {% if flag?(:linux) %}
          def self.write(a, {% if flag?(:x) %} @[Deprecated] {% end %} b = nil)
          end
          {% if flag?(:musl) %}
            def musl_only; end
          {% end %}
        {% end %}
      end
      CR
    r = find(t, "read")
    r.signature.not_nil!.to_s.should eq "(a : String, b = nil) : String"
    w = find(t, "write")
    w.signature.not_nil!.params.map(&.name).should eq ["a", "b"]
    Cond.all(w.conditions, linux).should be_true
    Cond.all(w.conditions, Set{"win32"}).should be_false
    m = find(t, "musl_only")
    Cond.all(m.conditions, linux).should be_false
    Cond.all(m.conditions, linux | Set{"musl"}).should be_true
  end

  it "gives no item for a def named by `{{ }}`" do
    t = items_of("class F\n  {% begin %}\n    def {{name.id}}(x)\n    end\n  {% end %}\n  def ok; end\nend\n")
    names = [] of String
    t.each_item { |i| names << i.name }
    names.should eq ["F", "ok"]
  end

  it "lowers declarations inside `begin ... end` blocks" do
    t = items_of(<<-CR)
      begin
        require "./dep"
        X = 1
        alias Num = Int32

        class Top
          def top_method; end
        end

        begin
          module NestedMod
            def deep; end
          end
        end
      end

      begin
      end

      class Outer
        begin
          include Mix
          extend ClassMix
          @raw : String

          # Doc for foo
          @[Deprecated]
          private def foo : Int32
            @assigned = 1
          end

          protected def bar; end
          getter value : Int32

          begin
            def nested_in_class; end
          end
        end
      end
      CR

    t.requires.map(&.path).should eq ["./dep"]
    find(t, "X").detail.should eq "1"
    find(t, "Num").kind.should eq ItemKind::Alias
    find(t, "Top").kind.should eq ItemKind::Class
    find(t, "top_method").kind.should eq ItemKind::Def
    find(t, "NestedMod").kind.should eq ItemKind::Module
    find(t, "deep").kind.should eq ItemKind::Def

    outer = find(t, "Outer")
    outer.includes.should eq ["Mix"]
    outer.extends.should eq ["ClassMix"]

    foo = find(t, "foo")
    foo.visibility.should eq Visibility::Private
    foo.annotations.should eq ["Deprecated"]
    foo.doc.should eq "Doc for foo"
    foo.signature.not_nil!.return_type.should eq "Int32"

    bar = find(t, "bar")
    bar.visibility.should eq Visibility::Protected
    bar.annotations.should be_empty

    val = find(t, "value")
    val.origin.should eq Origin::Macro
    val.signature.not_nil!.return_type.should eq "Int32"
    outer.children.map(&.name).should contain("@raw")
    outer.children.map(&.name).should contain("@assigned")
    outer.children.map(&.name).should contain("@value")
    outer.children.map(&.name).should contain("nested_in_class")
  end

  it "skips exception-handling `begin ... rescue/ensure ... end` blocks" do
    t = items_of(<<-CR)
      begin
        class InRescue; end
      rescue
        class InHandler; end
      end

      begin
        class InEnsure; end
      ensure
        class InCleanup; end
      end
      CR
    t.items.should be_empty
  end

  it "recovers declarations from half-typed code" do
    ["x.", "if x"].each do |broken|
      t = items_of("module M\n  class A < B\n    def foo\n      #{broken}\n    end\n    def bar; end\n  end\n  def baz; end\nend\n")
      t.recovered.should be_true
      m = t.items[0]
      {m.kind, m.name}.should eq({ItemKind::Module, "M"})
      names = [] of String
      t.each_item { |i| names << i.name }
      names.should contain("A")
      names.should contain("foo")
      names.should contain("bar")
    end

    # Half-typed `y = ` before `end` stays contained because `end` is reserved,
    # keeping `M` and `A` intact without error recovery.
    t = items_of("module M\n  class A < B\n    def foo\n      y = \n    end\n    def bar; end\n  end\n  def baz; end\nend\n")
    t.recovered.should be_false
    m = t.items[0]
    {m.kind, m.name}.should eq({ItemKind::Module, "M"})
    m.children.map(&.name).should eq ["A", "baz"]
    m.children[0].children.map(&.name).should eq ["foo", "bar"]
  end

  it "records declaration-level MacroCalls with call metadata" do
    src = <<-CR
      # Builds a node class.
      @[CustomAnn]
      private node MyNode do
        def foo; end
      end

      DSL.define :a, key: 1, "quoted": 2, *rest, **opts
      ::Bar::Baz(Int32).register(1, 2) { 3 }
      DSL[Foo, mode: :fast]?
      enable_feature
      foo.bar 1
      A + B

      class Holder
        # Holder doc
        @[FieldAnn]
        protected getter x : Int32
        record Point, a : Int32
        {% if flag?(:linux) %}
          setup_linux
        {% end %}
      end
      CR
    t = items_of(src)

    t.macro_calls.map(&.name).should eq ["node", "define", "register", "[]?", "enable_feature"]

    node_mc = t.macro_calls[0]
    node_mc.receiver.should be_nil
    node_mc.name.should eq "node"
    src.byte_slice(node_mc.name_range.start, node_mc.name_range.size).should eq "node"
    node_mc.has_block.should be_true
    br = node_mc.block_range.not_nil!
    src.byte_slice(br.start, br.size).should eq "do\n  def foo; end\nend"
    node_mc.pos_count.should eq 1
    node_mc.named_keys.should be_empty
    node_mc.has_splat.should be_false
    node_mc.has_double_splat.should be_false
    node_mc.visibility.should eq Visibility::Private
    node_mc.doc.should eq "Builds a node class."
    node_mc.annotations.should eq ["CustomAnn"]
    node_mc.conditions.should be_empty
    node_mc.builtin.should be_false

    dsl_mc = t.macro_calls[1]
    dsl_mc.receiver.should eq "DSL"
    dsl_mc.name.should eq "define"
    dsl_mc.has_block.should be_false
    dsl_mc.block_range.should be_nil
    dsl_mc.pos_count.should eq 1
    dsl_mc.named_keys.should eq ["key", "quoted"]
    dsl_mc.has_splat.should be_true
    dsl_mc.has_double_splat.should be_true
    dsl_mc.builtin.should be_false

    gen_mc = t.macro_calls[2]
    gen_mc.receiver.should eq "::Bar::Baz(Int32)"
    gen_mc.name.should eq "register"
    gen_mc.has_block.should be_true
    gen_mc.block_range.should_not be_nil
    gen_mc.pos_count.should eq 2

    idx_mc = t.macro_calls[3]
    idx_mc.receiver.should eq "DSL"
    idx_mc.name.should eq "[]?"
    idx_mc.pos_count.should eq 1
    idx_mc.named_keys.should eq ["mode"]
    idx_mc.has_block.should be_false

    bare_mc = t.macro_calls[4]
    bare_mc.receiver.should be_nil
    bare_mc.name.should eq "enable_feature"
    bare_mc.range.should eq bare_mc.name_range
    bare_mc.block_range.should be_nil
    bare_mc.has_block.should be_false
    bare_mc.pos_count.should eq 0
    bare_mc.builtin.should be_false

    holder = find(t, "Holder")
    holder.macro_calls.map(&.name).should eq ["getter", "record", "setup_linux"]

    getter_mc = holder.macro_calls[0]
    getter_mc.builtin.should be_true
    getter_mc.visibility.should eq Visibility::Protected
    getter_mc.doc.should eq "Holder doc"
    getter_mc.annotations.should eq ["FieldAnn"]

    record_mc = holder.macro_calls[1]
    record_mc.builtin.should be_true

    linux_mc = holder.macro_calls[2]
    linux_mc.builtin.should be_false
    Cond.all(linux_mc.conditions, Set{"linux"}).should be_true
    Cond.all(linux_mc.conditions, Set{"win32"}).should be_false
  end

  it "tracks monotonic intra-file statement order per scope" do
    t = items_of(<<-CR)
      require "./a"
      include TopMod
      dsl_top 1
      begin
        extend TopExt
        {% if flag?(:linux) %}
          X = 1
        {% end %}
      end
      class Outer
        include M1
        getter val : Int32
        extend M2
        custom_macro
        module Inner
          include IM
          def f; end
        end
        def g; end
      end
      CR

    # Top-level scope order: require(0) < include(1) < dsl_top(2) < extend(3) < X(4) < Outer(5)
    t.requires[0].order.should eq 0_u32
    t.mixins[0].order.should eq 1_u32
    t.macro_calls[0].order.should eq 2_u32
    t.mixins[1].order.should eq 3_u32
    find(t, "X").order.should eq 4_u32
    outer = find(t, "Outer")
    outer.order.should eq 5_u32

    # Outer body starts its own scope at 0:
    # include M1(0) < getter val(1) < extend M2(2) < custom_macro(3) < Inner(4) < def g(5)
    outer.includes.should eq ["M1"]
    outer.include_orders.should eq [0_u32]
    outer.macro_calls[0].order.should eq 1_u32
    find(t, "val").order.should eq 1_u32
    outer.extends.should eq ["M2"]
    outer.extend_orders.should eq [2_u32]
    outer.macro_calls[1].order.should eq 3_u32
    inner = find(t, "Inner")
    inner.order.should eq 4_u32
    find(t, "g").order.should eq 5_u32

    # Inner body starts its own scope at 0:
    inner.include_orders.should eq [0_u32]
    find(t, "f").order.should eq 1_u32
  end

  it "updates spans with Item#apply_mapped_spans and preserves MacroCall moves" do
    t1 = items_of("class A\n  def f(x : Int32); end\n  my_call\nend\n")
    t2 = items_of("\n\nclass A\n  def f(x : Int32); end\n  my_call\nend\n")
    t1.fingerprint.should eq t2.fingerprint
    t1.move_to(t2)
    t1.items[0].macro_calls[0].range.should eq t2.items[0].macro_calls[0].range

    f = find(t1, "f")
    new_range = TextRange.new(10_u32, 30_u32)
    new_name = TextRange.new(14_u32, 15_u32)
    new_param = TextRange.new(16_u32, 25_u32)
    f.apply_mapped_spans(new_range, new_name, expansion: {7_u32, TextRange.new(0_u32, 20_u32)},
      exact_source: true, param_ranges: [new_param])
    f.range.should eq new_range
    f.name_range.should eq new_name
    f.origin.should eq Origin::Macro
    f.expansion.should eq({7_u32, TextRange.new(0_u32, 20_u32)})
    f.exact_source?.should be_true
    f.signature.not_nil!.params[0].range.should eq new_param
  end

  it "records {% for %}, {{ }}, and {% %} in source order, and not inside a def" do
    src = <<-CR
      require "./a"
      {{ gen_consts }}
      {% version = 1 %}
      class Holder
        # One method per name.
        @[Generated]
        {% for name in NAMES %}
          def {{name.id}}; end
        {% end %}
        def fixed; end

        def hidden
          {% for z in ZS %}
            def {{z.id}}; end
          {% end %}
          {{ also_hidden }}
        end
      end
      CR
    t = items_of(src)
    t.requires[0].order.should eq 0_u32
    t.inline_macros.map(&.kind).should eq [InlineKind::Expression, InlineKind::Statement]
    t.inline_macros.map(&.order).should eq [1_u32, 2_u32]
    find(t, "Holder").order.should eq 3_u32

    expr = t.inline_macros[0]
    src.byte_slice(expr.range.start, expr.range.size).should eq "{{ gen_consts }}"
    expr.text_hash.should eq StableHash.hash(src.byte_slice(expr.range.start, expr.range.size))
    expr.visibility.should eq Visibility::Public
    expr.doc.should be_nil
    expr.annotations.should be_empty
    expr.conditions.should be_empty

    assign = t.inline_macros[1]
    src.byte_slice(assign.range.start, assign.range.size).should eq "{% version = 1 %}"
    assign.kind.should eq InlineKind::Statement

    holder = find(t, "Holder")
    holder.inline_macros.map(&.kind).should eq [InlineKind::For]
    f = holder.inline_macros[0]
    f.order.should eq 0_u32
    find(t, "fixed").order.should eq 1_u32
    f.doc.should eq "One method per name."
    f.annotations.should eq ["Generated"]
    f.conditions.should be_empty
    for_text = src.byte_slice(f.range.start, f.range.size)
    for_text.should contain("{% for name in NAMES %}")
    f.text_hash.should eq StableHash.hash(for_text)
    # The loop body is not expanded statically.
    names = [] of String
    t.each_item { |i| names << i.name }
    names.should eq ["Holder", "fixed", "hidden"]
  end

  it "does not record top-level pure-flag skip_file, and does record an unknown guard" do
    flagged = items_of("{% skip_file if flag?(:win32) %}\nclass B; end\n")
    flagged.inline_macros.should be_empty
    Cond.all(find(flagged, "B").conditions, Set{"win32"}).should be_false
    Cond.all(find(flagged, "B").conditions, Set{"linux"}).should be_true

    unless_flag = items_of("{% skip_file unless flag?(:unix) %}\nclass U; end\n")
    unless_flag.inline_macros.should be_empty

    bare = items_of("class A; end\n{% skip_file %}\nclass B; end\n")
    bare.inline_macros.should be_empty
    expect_raises(Exception, /no item B/) { find(bare, "B") }

    src = "{% skip_file if compare_versions(X, \"1.0\") > 0 %}\nclass C; end\n"
    unknown = items_of(src)
    unknown.inline_macros.map(&.kind).should eq [InlineKind::Statement]
    skip = unknown.inline_macros[0]
    skip.order.should eq 0_u32
    find(unknown, "C").order.should eq 1_u32
    src.byte_slice(skip.range.start, skip.range.size).should contain("compare_versions")
    Cond.all(find(unknown, "C").conditions, Set{"linux"}).should be_nil

    mixed = items_of("{% skip_file if flag?(:linux) && compare_versions(X, \"1\") > 0 %}\nclass D; end\n")
    mixed.inline_macros.map(&.kind).should eq [InlineKind::Statement]
    guard = find(mixed, "D").conditions[0]
    guard.has_unknown?.should be_true
    # `skip_file if flag && unknown` is false when the flag is unset, so the
    # rest of the file stays visible. With the flag set, the guard is unknown.
    guard.eval(Set(String).new).should be_true
    guard.eval(Set{"linux"}).should be_nil
  end

  it "records {% %} inside a type, including skip_file, and keeps the following def" do
    t = items_of(<<-CR)
      class A
        {% skip_file %}
        {% n = 1 %}
        def b; end
      end
      CR
    a = find(t, "A")
    a.inline_macros.map(&.kind).should eq [InlineKind::Statement, InlineKind::Statement]
    a.inline_macros.map(&.order).should eq [0_u32, 1_u32]
    find(t, "b").order.should eq 2_u32
    a.inline_macros[0].conditions.should be_empty
  end

  it "records an unknown {% if %} before its static fallback, including a later elsif" do
    src = <<-CR
      {% if compare_versions(Crystal::VERSION, "1.0.0") > 0 %}
        class V; end
      {% end %}
      {% if flag?(:win32) %}
        class W; end
      {% elsif compare_versions(Crystal::VERSION, "1") > 0 %}
        class N; end
      {% else %}
        class O; end
      {% end %}
      {% if flag?(:linux) %}
        class L; end
      {% end %}
      CR
    t = items_of(src)
    t.inline_macros.map(&.kind).should eq [InlineKind::CondIf, InlineKind::CondIf]
    v = find(t, "V")
    v.conditions.map(&.has_unknown?).should eq [true]
    Cond.all(v.conditions, Set{"linux"}).should be_nil
    t.inline_macros[0].order.should be < v.order
    src.byte_slice(t.inline_macros[0].range.start, t.inline_macros[0].range.size).should contain("class V")

    t.inline_macros[1].order.should be < find(t, "W").order
    src.byte_slice(t.inline_macros[1].range.start, t.inline_macros[1].range.size).should contain("elsif")
    Cond.all(find(t, "W").conditions, Set{"win32"}).should be_true
    n_cond = find(t, "N").conditions
    n_cond.any?(&.has_unknown?).should be_true
    Cond.all(n_cond, Set{"win32"}).should be_false
    find(t, "O").conditions.any?(&.has_unknown?).should be_true
    # Pure flag: static only.
    find(t, "L").conditions.map(&.has_unknown?).should eq [false]
  end

  it "records a standalone {{ }} inside a pure-flag {% if %} and not a name splice" do
    src = <<-CR
      {% if flag?(:linux) %}
        {{ "def from_flag; end".id }}
      {% end %}
      class F
        {% begin %}
          def {{name.id}}(x)
          end
        {% end %}
        def ok; end
      end
      CR
    t = items_of(src)
    exprs = t.inline_macros.select(&.kind.expression?)
    exprs.size.should eq 1
    src.byte_slice(exprs[0].range.start, exprs[0].range.size).should contain("from_flag")
    find(t, "F").inline_macros.map(&.kind).should eq [InlineKind::Begin]
    names = [] of String
    t.each_item { |i| names << i.name }
    names.should eq ["F", "ok"]
  end

  it "records {% for %} and {% %} nested in a pure-flag {% if %} in source order" do
    linux = Items.flags_for_triple("x86_64-unknown-linux-gnu")
    t = items_of(<<-CR)
      {% if flag?(:linux) %}
        def early; end
        {% hooks = 1 %}
        {% for m in METHODS %}
          def {{m.id}}; end
        {% end %}
        def late; end
      {% end %}
      CR
    t.inline_macros.map(&.kind).should eq [InlineKind::Statement, InlineKind::For]
    early = find(t, "early")
    late = find(t, "late")
    stmt, loop = t.inline_macros
    early.order.should be < stmt.order
    stmt.order.should be < loop.order
    loop.order.should be < late.order
    [early, late].each do |item|
      Cond.all(item.conditions, linux).should be_true
      Cond.all(item.conditions, Set{"win32"}).should be_false
    end
    [stmt, loop].each do |im|
      im.conditions.map(&.has_unknown?).should eq [false]
      Cond.all(im.conditions, linux).should be_true
      Cond.all(im.conditions, Set{"win32"}).should be_false
    end
    names = [] of String
    t.each_item { |i| names << i.name }
    names.should eq ["early", "late"]
  end

  it "records a nested unknown {% if %} under the outer flag, before the fallback class" do
    linux = Items.flags_for_triple("x86_64-unknown-linux-gnu")
    t = items_of(<<-CR)
      {% if flag?(:linux) %}
        {% if compare_versions(Crystal::VERSION, "1") > 0 %}
          class Inner; end
        {% end %}
      {% end %}
      CR
    t.inline_macros.map(&.kind).should eq [InlineKind::CondIf]
    cond_if = t.inline_macros[0]
    inner = find(t, "Inner")
    cond_if.order.should be < inner.order
    Cond.all(cond_if.conditions, linux).should be_true
    Cond.all(cond_if.conditions, Set{"win32"}).should be_false
    inner.conditions.size.should eq 2
    inner.conditions[0].has_unknown?.should be_false
    inner.conditions[1].has_unknown?.should be_true
    Cond.all(inner.conditions, linux).should be_nil
    Cond.all(inner.conditions, Set{"win32"}).should be_false
  end

  it "records {% begin %} only when its body is dynamic, and still lowers static fallbacks" do
    static_src = <<-CR
      class F
        {% begin %}
          # Reads it.
          def self.read(name : String) : String
          end
        {% end %}
      end
      CR
    static_tree = items_of(static_src)
    find(static_tree, "F").inline_macros.should be_empty
    find(static_tree, "read").doc.should eq "Reads it."

    flag_only = items_of(<<-CR)
      {% begin %}
        {% if flag?(:linux) %}
          class A; end
        {% end %}
      {% end %}
      CR
    flag_only.inline_macros.should be_empty
    Cond.all(find(flag_only, "A").conditions, Set{"linux"}).should be_true

    var_src = <<-CR
      module M
        {% begin %}
          %foo
          def bar; end
        {% end %}
      end
      CR
    var_tree = items_of(var_src)
    m = find(var_tree, "M")
    m.inline_macros.map(&.kind).should eq [InlineKind::Begin]
    m.inline_macros[0].order.should be < find(var_tree, "bar").order
    var_src.byte_slice(m.inline_macros[0].range.start, m.inline_macros[0].range.size).should contain("%foo")

    named = items_of("class F\n  {% begin %}\n    def {{name.id}}(x)\n    end\n  {% end %}\n  def ok; end\nend\n")
    find(named, "F").inline_macros.map(&.kind).should eq [InlineKind::Begin]
    names = [] of String
    named.each_item { |i| names << i.name }
    names.should eq ["F", "ok"]

    looped = items_of(<<-CR)
      {% begin %}
        @[Ann]
        {% for x in xs %}
          def {{x.id}}; end
        {% end %}
        def after; end
      {% end %}
      CR
    looped.inline_macros.map(&.kind).should eq [InlineKind::Begin, InlineKind::For]
    begin_im, for_im = looped.inline_macros
    after = find(looped, "after")
    begin_im.order.should be < for_im.order
    for_im.order.should be < after.order
    for_im.annotations.should eq ["Ann"]
    after.annotations.should be_empty
    names = [] of String
    looped.each_item { |i| names << i.name }
    names.should eq ["after"]
  end

  it "keeps a gapped def and records the dynamic begin plus the unknown param {% if %}" do
    src = <<-CR
      class F
        {% begin %}
          def self.read(a : String, {% if compare_versions(Crystal::VERSION, "1.5.0") >= 0 %} @[Deprecated] {% end %} b = nil) : String
          end
        {% end %}
      end
      CR
    t = items_of(src)
    r = find(t, "read")
    r.signature.not_nil!.to_s.should eq "(a : String, b = nil) : String"
    kinds = find(t, "F").inline_macros
    kinds.map(&.kind).should eq [InlineKind::Begin, InlineKind::CondIf]
    kinds[0].order.should be < r.order
    r.order.should be < kinds[1].order
    src.byte_slice(kinds[1].range.start, kinds[1].range.size).should contain("compare_versions")
    kinds[1].text_hash.should eq StableHash.hash(src.byte_slice(kinds[1].range.start, kinds[1].range.size))
  end

  it "recovers a {% for %} from `private {% for %}` and keeps the annotation" do
    t = items_of(<<-CR)
      class A
        @[Ann]
        private {% for x in xs %}
          def {{x.id}}; end
        {% end %}
        def kept; end
      end
      CR
    t.recovered.should be_true
    a = find(t, "A")
    a.inline_macros.map(&.kind).should eq [InlineKind::For]
    a.inline_macros[0].annotations.should eq ["Ann"]
    # The grammar wraps `private {% for %}` in a visibility modifier, so the
    # loop is private even though the for itself sits in an ERROR node.
    a.inline_macros[0].visibility.should eq Visibility::Private
    find(t, "kept").visibility.should eq Visibility::Private
    names = [] of String
    t.each_item { |i| names << i.name }
    names.should eq ["A", "kept"]
  end

  it "recovers downstream private/protected defs and annotations across an unclosed def (MISSING end)" do
    src = <<-CR
      class Interpreter
        @[NoInline]
        def foo(x : Value)
          x.truthy?

        private def bar(y : Int32) : Bool
          true
        end

        protected def baz
          1
        end

        # Doc for qux
        @[AlwaysInline]
        private def qux : String
          "ok"
        end
      end
      CR
    t = items_of(src)
    interp = find(t, "Interpreter")
    interp.children.map(&.name).should eq ["foo", "bar", "baz", "qux"]

    foo = find(t, "foo")
    foo.annotations.should eq ["NoInline"]
    foo.signature.not_nil!.params.map(&.name).should eq ["x"]

    bar = find(t, "bar")
    bar.visibility.should eq Visibility::Private
    bar.annotations.should be_empty
    bar.signature.not_nil!.to_s.should eq "(y : Int32) : Bool"

    baz = find(t, "baz")
    baz.visibility.should eq Visibility::Protected
    baz.annotations.should be_empty

    qux = find(t, "qux")
    qux.visibility.should eq Visibility::Private
    qux.doc.should eq "Doc for qux"
    qux.annotations.should eq ["AlwaysInline"]
    qux.signature.not_nil!.return_type.should eq "String"
  end

  it "recovers downstream private/protected defs across an unclosed def with header error (missing closing paren)" do
    src = <<-CR
      class Interpreter
        @[NoInline]
        def foo(x : Value
          x.truthy?

        private def bar(y : Int32) : Bool
          true
        end

        protected def baz
          1
        end

        # Doc for qux
        @[AlwaysInline]
        private def qux : String
          "ok"
        end
      end
      CR
    Syntax::Parser.new.parse(src).has_error?.should be_true
    t = items_of(src)
    interp = find(t, "Interpreter")
    interp.children.map(&.name).should eq ["foo", "bar", "baz", "qux"]
    find(t, "foo").annotations.should eq ["NoInline"]
    bar = find(t, "bar")
    bar.visibility.should eq Visibility::Private
    bar.annotations.should be_empty
    bar.signature.not_nil!.to_s.should eq "(y : Int32) : Bool"
    find(t, "baz").visibility.should eq Visibility::Protected
    qux = find(t, "qux")
    qux.visibility.should eq Visibility::Private
    qux.doc.should eq "Doc for qux"
    qux.annotations.should eq ["AlwaysInline"]
    qux.signature.not_nil!.return_type.should eq "String"
  end

  it "recovers mixed downstream declarations and avoids misattributing spilled ivars across an unclosed def" do
    src = <<-CR
      class Box
        @[NoInline]
        def foo(x : Value)
          @local_in_foo = 1

        include Mix

        def bar
          @inside_bar = 2
        end

        CONST = 1
        @typed : Int32
        @init = 1
        getter prop : String
        record Rec, a : Int32

        # Nested struct doc
        @[Packed]
        private struct Sub
        end

        private def baz
          3
        end
      end
      CR
    t = items_of(src)
    box = find(t, "Box")
    box.includes.should eq ["Mix"]
    box.macro_calls.map(&.name).should eq ["getter", "record"]
    box.children.map(&.name).should eq ["foo", "@local_in_foo", "bar", "@inside_bar", "CONST", "@typed", "@init", "prop", "@prop", "Rec", "Sub", "baz"]

    foo = find(t, "foo")
    foo.annotations.should eq ["NoInline"]
    local_iv = box.children.find! { |c| c.name == "@local_in_foo" }
    local_iv.origin.should eq Origin::Assigned
    local_iv.doc.should eq "foo"

    # `@init = 1` at class level must stay an initializer, NOT Origin::Assigned of `foo`.
    class_iv = box.children.find! { |c| c.name == "@init" }
    class_iv.origin.should eq Origin::Source
    class_iv.initializer?.should be_true

    bar_iv = box.children.find! { |c| c.name == "@inside_bar" }
    bar_iv.origin.should eq Origin::Assigned
    bar_iv.doc.should eq "bar"

    sub = find(t, "Sub")
    sub.kind.should eq ItemKind::Struct
    sub.visibility.should eq Visibility::Private
    sub.doc.should eq "Nested struct doc"
    sub.annotations.should eq ["Packed"]

    baz = find(t, "baz")
    baz.visibility.should eq Visibility::Private
    baz.annotations.should be_empty
  end

  # Regression coverage for #53.
  it "collects op_assign (||=/&&=) and multi-target ivar/cvar assignments" do
    src = <<-CR
      class Holder
        def initialize(host : String, port = 80)
          @host, @port = host, port
          _, @tag = 1, "ok"
          @x, @y = {10, true}
          @in_init ||= Service.new
          tmp = 1
          @from_local = tmp
        end

        def ensure_svc
          @svc ||= Service.new
          @and &&= Service.new
          @@inst ||= Service.new
        end
      end
      CR
    t = items_of(src)
    holder = find(t, "Holder")
    by_name = ->(name : String) { holder.children.find! { |c| c.name == name } }

    by_name.call("@host").origin.should eq Origin::Assigned
    by_name.call("@host").detail.should eq ": String"
    by_name.call("@port").origin.should eq Origin::Assigned
    by_name.call("@port").detail.should eq "= 80"
    by_name.call("@tag").origin.should eq Origin::Assigned
    by_name.call("@tag").detail.should eq "\"ok\""
    by_name.call("@x").detail.should eq "10"
    by_name.call("@y").detail.should eq "true"
    by_name.call("@in_init").origin.should eq Origin::OpAssigned
    by_name.call("@in_init").detail.should eq "Service.new"
    by_name.call("@from_local").detail.should eq "?"
    by_name.call("@svc").origin.should eq Origin::OpAssigned
    by_name.call("@svc").detail.should eq "Service.new"
    by_name.call("@and").origin.should eq Origin::OpAssigned
    by_name.call("@and").detail.should eq "Service.new"
    by_name.call("@@inst").origin.should eq Origin::OpAssigned
    by_name.call("@@inst").kind.should eq ItemKind::ClassVar
    by_name.call("@@inst").detail.should eq "Service.new"
  end
end

describe "ItemTree#fingerprint" do
  base = "class A\n  # doc\n  def foo(x)\n    x + 1\n  end\nend\n"

  it "ignores def bodies and whitespace" do
    a = items_of(base).fingerprint
    items_of(base.sub("x + 1", "x * 2 + call(3)")).fingerprint.should eq a
    items_of("\n\n" + base).fingerprint.should eq a
  end

  it "changes when only a macro body changes, and ignores def bodies" do
    macro_a = items_of("macro m\n  def alpha; end\nend\n")
    macro_b = items_of("macro m\n  def beta; end\nend\n")
    macro_a.items[0].kind.macro?.should be_true
    macro_a.items[0].body_hash.should_not eq 0_u64
    macro_a.items[0].body_hash.should_not eq macro_b.items[0].body_hash
    macro_a.fingerprint.should_not eq macro_b.fingerprint
    macro_a.structural_fingerprint.should_not eq macro_b.structural_fingerprint

    empty = items_of("macro m; end\n")
    empty.items[0].body_hash.should_not eq 0_u64
    empty.items[0].body_hash.should_not eq macro_a.items[0].body_hash

    def_a = items_of("def m\n  1\nend\n")
    def_b = items_of("def m\n  2\nend\n")
    def_a.items[0].body_hash.should eq 0_u64
    def_a.fingerprint.should eq def_b.fingerprint
  end

  it "changes when declarations change" do
    a = items_of(base).fingerprint
    items_of(base.sub("foo(x)", "foo(x, y)")).fingerprint.should_not eq a
    items_of(base.sub("# doc", "# other")).fingerprint.should_not eq a
    items_of(base.sub("class A", "class B")).fingerprint.should_not eq a
    items_of(base + "require \"x\"\n").fingerprint.should_not eq a
  end

  it "distinguishes fingerprint from structural_fingerprint when editing inside a MacroCall block" do
    dsl = <<-CR
      node MyNode do
        def foo
          1 + 2
        end
      end
      CR
    edited_block = dsl.sub("1 + 2", "3 * 4")
    edited_args = dsl.sub("node MyNode do", "node MyNode, extra: true do")

    t0 = items_of(dsl)
    t1 = items_of(edited_block)
    t2 = items_of(edited_args)

    t1.fingerprint.should_not eq t0.fingerprint
    t1.structural_fingerprint.should eq t0.structural_fingerprint

    t2.fingerprint.should_not eq t0.fingerprint
    t2.structural_fingerprint.should_not eq t0.structural_fingerprint
  end

  it "ignores inline-macro text in structural_fingerprint and moves inline ranges" do
    src = <<-CR
      {% for x in xs %}
        def {{x.id}}
          1 + 2
        end
      {% end %}
      class A
        {{ foo }}
      end
      CR
    edited_body = src.sub("1 + 2", "3 * 4")
    edited_expr = src.sub("{{ foo }}", "{{ bar }}")
    added = src.sub("class A", "{% n = 1 %}\nclass A")

    t0 = items_of(src)
    t_body = items_of(edited_body)
    t_expr = items_of(edited_expr)
    t_added = items_of(added)

    t_body.fingerprint.should_not eq t0.fingerprint
    t_body.structural_fingerprint.should eq t0.structural_fingerprint
    t_expr.fingerprint.should_not eq t0.fingerprint
    t_expr.structural_fingerprint.should eq t0.structural_fingerprint
    t_added.fingerprint.should_not eq t0.fingerprint
    t_added.structural_fingerprint.should_not eq t0.structural_fingerprint

    shifted = items_of("\n\n" + src)
    t0.fingerprint.should eq shifted.fingerprint
    t0.move_to(shifted)
    t0.inline_macros[0].range.should eq shifted.inline_macros[0].range
    find(t0, "A").inline_macros[0].range.should eq find(shifted, "A").inline_macros[0].range
  end

  it "covers trailing heredoc_body siblings in MacroCall range, text_hash, and fingerprint" do
    src = <<-CR
      class Task
        private help_message <<-TEXT
          old body
        TEXT
      end
      CR
    edited = src.sub("old body", "new body")

    t0 = items_of(src)
    t1 = items_of(edited)

    mc0 = find(t0, "Task").macro_calls.first
    mc1 = find(t1, "Task").macro_calls.first
    call_text = src.byte_slice(mc0.range.start, mc0.range.size)
    call_text.should start_with("help_message <<-TEXT")
    call_text.should contain("old body")
    mc0.text_hash.should_not eq mc1.text_hash
    t0.fingerprint.should_not eq t1.fingerprint
  end
end

describe Cond do
  it "reports unknown structure independently of three-valued eval" do
    Cond::Flag.new("linux").has_unknown?.should be_false
    Cond::Unknown.new("compare_versions(a, b)").has_unknown?.should be_true
    Cond::Not.new(Cond::Flag.new("linux")).has_unknown?.should be_false
    Cond::Not.new(Cond::Unknown.new("x")).has_unknown?.should be_true

    both_flags = Cond::And.new(Cond::Flag.new("linux"), Cond::Not.new(Cond::Flag.new("musl")))
    both_flags.has_unknown?.should be_false
    both_flags.eval(Set{"linux"}).should be_true

    and_unknown = Cond::And.new(Cond::Flag.new("linux"), Cond::Unknown.new("cmp"))
    and_unknown.has_unknown?.should be_true
    # Unknown does not stop a false flag from deciding the conjunction.
    and_unknown.eval(Set(String).new).should be_false
    and_unknown.eval(Set{"linux"}).should be_nil

    or_unknown = Cond::Or.new(Cond::Flag.new("linux"), Cond::Unknown.new("cmp"))
    or_unknown.has_unknown?.should be_true
    or_unknown.eval(Set{"linux"}).should be_true
    or_unknown.eval(Set(String).new).should be_nil
    Cond::Or.new(Cond::Flag.new("a"), Cond::Flag.new("b")).has_unknown?.should be_false
  end
end

describe Items do
  it "deep_clone does not share items that span mapping mutates" do
    tree = items_of(<<-CR)
      class Box
        def foo(x : Int32)
          1
        end
      end
      CR
    clone = tree.deep_clone
    original = find(tree, "foo")
    copied = find(clone, "foo")
    copied.same?(original).should be_false
    copied.annotations << "Mark"
    original.annotations.includes?("Mark").should be_false
    copied.apply_mapped_spans(TextRange.new(4_u32, 9_u32), TextRange.new(4_u32, 7_u32))
    original.range.should_not eq copied.range
    box = find(tree, "Box")
    box_copy = find(clone, "Box")
    box_copy.same?(box).should be_false
    box_copy.children.clear
    box.children.empty?.should be_false
    box_copy.mixins << Mixin.new("Z", false, TextRange.new(0_u32, 1_u32), [] of Cond, 0_u32)
    box.mixins.any? { |m| m.path == "Z" }.should be_false
  end

  it "computes compiler-style target flags" do
    Items.flags_for_triple("x86_64-unknown-linux-gnu").should eq Set{"x86_64", "unknown", "linux", "gnu", "bits64", "unix"}
    Items.flags_for_triple("aarch64-apple-darwin").should contain("darwin")
    win = Items.flags_for_triple("x86_64-pc-windows-msvc")
    win.should contain("win32")
    win.should_not contain("unix")
  end

  it "skips eager static fallback lowering of dynamic macro blocks when requested and supports lazy fallback" do
    src = <<-CR
      {% if flag?(:linux) %}
        def static_flag_def; end
      {% end %}
      {% if env("SOME_FLAG") %}
        def dynamic_if_def; end
      {% else %}
        def dynamic_else_def; end
      {% end %}
      {% begin %}
        {% x = 1 %}
        def dynamic_begin_def; end
      {% end %}
      CR
    Syntax::Parser.with_tree(src) do |tree|
      skipped = Items::Lower.lower(tree, Items::ItemKind::Class, skip_dynamic_fallback: true)
      # Flag-known conditionals still lower normally; dynamic ones record only inline macros.
      skipped.items.map(&.name).should eq ["static_flag_def"]
      skipped.inline_macros.map(&.kind).should eq [Items::InlineKind::CondIf, Items::InlineKind::Begin]

      if_node = tree.node_at(skipped.inline_macros[0].range.start, skipped.inline_macros[0].range.end, named: true).not_nil!
      if_fb = Items::Lower.lower_inline_fallback(tree, if_node, Items::ItemKind::Class)
      if_fb.items.map(&.name).should eq ["dynamic_if_def", "dynamic_else_def"]

      begin_node = tree.node_at(skipped.inline_macros[1].range.start, skipped.inline_macros[1].range.end, named: true).not_nil!
      begin_fb = Items::Lower.lower_inline_fallback(tree, begin_node, Items::ItemKind::Class)
      begin_fb.items.map(&.name).should eq ["dynamic_begin_def"]
    end
  end

  # #67: comments inside param lists must not be lowered as positional parameters.
  it "skips comments inside def, macro, and fun parameter lists" do
    t = items_of(<<-CR)
      class Route
        def self.with(
          id,
          # optional params
          node = nil,
          # trailing comment
          anchor : String? = nil,
        ) : String
          "/\#{id}"
        end

        macro build(
          # macro comment
          name,
          value = nil,
        )
        end
      end

      lib LibC
        fun printf(
          # format string
          fmt : UInt8*,
          ...
        ) : Int32
      end
      CR
    with_def = find(t, "with")
    sig = with_def.signature.not_nil!
    sig.params.map(&.name).should eq ["id", "node", "anchor"]
    sig.params.map(&.default).should eq [nil, "nil", "nil"]

    build_macro = find(t, "build")
    build_macro.signature.not_nil!.params.map(&.name).should eq ["name", "value"]

    printf_fun = find(t, "printf")
    printf_sig = printf_fun.signature.not_nil!
    printf_sig.params.map(&.name).should eq ["fmt"]
    printf_sig.variadic.should be_true
  end

  # #84: captured block-ivar parameters (`&@hook : T ->`, `&@cb`, `&@@chook`) record ivar/cvar types.
  it "records captured block-ivar and block-cvar parameter assignments" do
    t = items_of(<<-CR)
      class Config
        def hook(&@hook : Int32 ->)
        end

        def cb(&@cb)
        end

        def cvar(&@@chook : String -> Bool)
        end

        def assigned(&block)
          @assigned = block
        end
      end
      CR
    cfg = find(t, "Config")
    iv = ->(name : String) { cfg.children.find! { |i| i.name == name } }
    {iv.call("@hook").origin, iv.call("@hook").detail}.should eq({Origin::Param, ": Int32 ->"})
    {iv.call("@cb").origin, iv.call("@cb").detail}.should eq({Origin::Param, ": -> Nil"})
    {iv.call("@@chook").kind, iv.call("@@chook").origin, iv.call("@@chook").detail}.should eq({ItemKind::ClassVar, Origin::Param, ": String -> Bool"})
    {iv.call("@assigned").origin, iv.call("@assigned").detail}.should eq({Origin::Assigned, ": -> Nil"})
  end
end
