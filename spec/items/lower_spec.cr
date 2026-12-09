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
        instancevar @z : String @4:10 [macro]

      OUT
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
    ["x.", "if x", "y = "].each do |broken|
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
    node_mc.level2.should be_false

    dsl_mc = t.macro_calls[1]
    dsl_mc.receiver.should eq "DSL"
    dsl_mc.name.should eq "define"
    dsl_mc.has_block.should be_false
    dsl_mc.block_range.should be_nil
    dsl_mc.pos_count.should eq 1
    dsl_mc.named_keys.should eq ["key", "quoted"]
    dsl_mc.has_splat.should be_true
    dsl_mc.has_double_splat.should be_true
    dsl_mc.level2.should be_false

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
    bare_mc.level2.should be_false

    holder = find(t, "Holder")
    holder.macro_calls.map(&.name).should eq ["getter", "record", "setup_linux"]

    getter_mc = holder.macro_calls[0]
    getter_mc.level2.should be_true
    getter_mc.visibility.should eq Visibility::Protected
    getter_mc.doc.should eq "Holder doc"
    getter_mc.annotations.should eq ["FieldAnn"]

    record_mc = holder.macro_calls[1]
    record_mc.level2.should be_true

    linux_mc = holder.macro_calls[2]
    linux_mc.level2.should be_false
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
end

describe "ItemTree#fingerprint" do
  base = "class A\n  # doc\n  def foo(x)\n    x + 1\n  end\nend\n"

  it "ignores def bodies and whitespace" do
    a = items_of(base).fingerprint
    items_of(base.sub("x + 1", "x * 2 + call(3)")).fingerprint.should eq a
    items_of("\n\n" + base).fingerprint.should eq a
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
end

describe Items do
  it "computes compiler-style target flags" do
    Items.flags_for_triple("x86_64-unknown-linux-gnu").should eq Set{"x86_64", "unknown", "linux", "gnu", "bits64", "unix"}
    Items.flags_for_triple("aarch64-apple-darwin").should contain("darwin")
    win = Items.flags_for_triple("x86_64-pc-windows-msvc")
    win.should contain("win32")
    win.should_not contain("unix")
  end
end
