require "../spec_helper"
require "file_utils"
require "../../src/clear_ls/cache/pack"

include ClearLS

# Deep structural equality over every instance variable, so a field added
# to an item record but forgotten in the codec fails here.
private def same!(a, b, path = "") : Nil
  case a
  when Array
    b = b.as(Array)
    fail "#{path}: size #{a.size} != #{b.size}" unless a.size == b.size
    a.each_with_index { |x, i| same!(x, b[i], "#{path}[#{i}]") }
  when Items::Item, Items::ItemTree, Items::Cond, Items::Param, Items::Signature,
       Items::TypeHeader, Items::Require, Items::TopLevelMixin, Items::Mixin,
       Items::MacroCall, Items::InlineMacro
    fail "#{path}: #{a.class} != #{b.class}" unless a.class == b.class
    same_ivars!(a, b, path)
  else
    fail "#{path}: #{a.inspect} != #{b.inspect}" unless a == b
  end
end

private def same_ivars!(a : T, b, path) : Nil forall T
  b = b.as(T)
  {% for ivar in T.instance_vars %}
    same!(a.@{{ ivar.id }}, b.@{{ ivar.id }}, "#{path}.{{ ivar.id }}")
  {% end %}
end

private def lower(text : String) : Items::ItemTree
  Items::Lower.lower(Syntax::Parser.new.parse(text))
end

private def round_trip(trees : Hash(String, Items::ItemTree)) : Cache::Pack
  w = Cache::Writer.new(Cache::PackKind::Local, "test")
  trees.each { |path, t| w.add(Cache::FileMeta.new(path, 1_i64, 2_i64, 3_u64)) { |p| p.tree(t) } }
  Cache::Pack.new(w.to_slice)
end

SAMPLE = <<-CR
  require "./a"
  {% if flag?(:linux) && !flag?(:musl) || flag?(:darwin) %}
    require "./linux"
  {% end %}
  include Foo
  extend Bar

  # Docs.
  @[Flags]
  enum E : UInt8
    A = 1
    B
  end

  module Outer::Inner(T, *U)
    abstract class Base < Parent(T)
      include Comparable(Base)
      extend Helpers
      getter x : Int32 = 1
      property! y : String?
      record Point, a : Int32, b = 2
      @w = 1..2

      def initialize(@z : Int32 = 3); end

      private def self.f(a, ext int : Int32 = 1, *rest, k : String, **opts, &block : -> Nil) : Nil forall X
      end

      abstract def g : String
      protected macro m(x); end
      {% if compare_versions(Crystal::VERSION, "1.0.0") > 0 %}
        def newer; end
      {% end %}
    end
  end

  lib LibC
    alias Int = Int32
    type Handle = Void*
    struct S
      x : Int32
    end
    union U
      y : Int64
    end
    $errno : Int
    fun printf(fmt : UInt8*, ...) : Int32
    fun c_name = real_name(Int32) : Void
  end

  class Broken
    def ok; end
    def bad(
  CR

describe Cache do
  it "round-trips every field of an item tree" do
    tree = lower(SAMPLE)
    pack = round_trip({"/x/a.cr" => tree})
    back = pack.payload("/x/a.cr").not_nil!.tree
    same!(tree, back)
    back.fingerprint.should eq tree.fingerprint
    back.structural_fingerprint.should eq tree.structural_fingerprint
    pack.meta?("/x/a.cr").should eq Cache::FileMeta.new("/x/a.cr", 1_i64, 2_i64, 3_u64)
    pack.payload("/x/missing.cr").should be_nil
  end

  it "round-trips MacroCalls, statement orders, and block_range (nil and non-nil)" do
    src = <<-CR
      require "./dep"
      include TopMix
      # Top DSL macro
      @[TopAnn]
      private node MyNode do
        def inner; end
      end
      DSL.define :a, key: 1, *args, **opts
      bare_macro

      class Box
        include M1
        getter x : Int32
        extend M2
        {% if flag?(:linux) %}
          DSL[Foo, flag: true]
        {% end %}
      end
      CR
    tree = lower(src)
    tree.macro_calls.size.should eq 3
    tree.macro_calls[0].block_range.should_not be_nil
    tree.macro_calls[1].block_range.should be_nil
    box = tree.items[0]
    box.include_orders.should eq [0_u32]
    box.extend_orders.should eq [2_u32]
    box.macro_calls.map(&.level2).should eq [true, false]

    pack = round_trip({"/x/dsl.cr" => tree})
    back = pack.payload("/x/dsl.cr").not_nil!.tree
    same!(tree, back)
    back.fingerprint.should eq tree.fingerprint
    back.structural_fingerprint.should eq tree.structural_fingerprint
  end

  it "round-trips inline macros on the file and on a namespace" do
    src = <<-CR
      # Top loop.
      @[Top]
      {% for x in xs %}
        def {{x.id}}; end
      {% end %}
      {{ gen }}
      {% n = 1 %}
      {% if compare_versions(Crystal::VERSION, "1") > 0 %}
        class Newer; end
      {% end %}
      {% begin %}
        %tmp
        def from_begin; end
      {% end %}

      class Box
        # Inner.
        @[Inner]
        {% for m in METHODS %}
          def {{m.id}}; end
        {% end %}
        {% if flag?(:linux) && compare_versions(Crystal::VERSION, "1") > 0 %}
          def linux_new; end
        {% end %}
      end
      CR
    tree = lower(src)
    tree.inline_macros.map(&.kind).should eq [
      Items::InlineKind::For,
      Items::InlineKind::Expression,
      Items::InlineKind::Statement,
      Items::InlineKind::CondIf,
      Items::InlineKind::Begin,
    ]
    top_for = tree.inline_macros[0]
    top_for.doc.should eq "Top loop."
    top_for.annotations.should eq ["Top"]
    top_for.order.should eq 0_u32
    tree.inline_macros[3].order.should be < tree.items.find { |i| i.name == "Newer" }.not_nil!.order

    box = tree.items.find { |i| i.name == "Box" }.not_nil!
    box.inline_macros.map(&.kind).should eq [Items::InlineKind::For, Items::InlineKind::CondIf]
    box.inline_macros[0].doc.should eq "Inner."
    box.inline_macros[0].annotations.should eq ["Inner"]
    # Outer guards only: the unknown `flag? && compare_versions` lives in the
    # source and on the static fallback, not on the CondIf's condition list.
    box.inline_macros[1].conditions.should be_empty
    linux_new = box.children.find { |i| i.name == "linux_new" }.not_nil!
    linux_new.conditions[0].has_unknown?.should be_true
    box.inline_macros[1].order.should be < linux_new.order

    Cache::SCHEMA.should eq 7_u32
    pack = round_trip({"/x/inline.cr" => tree})
    back = pack.payload("/x/inline.cr").not_nil!.tree
    same!(tree, back)
    back.fingerprint.should eq tree.fingerprint
    back.structural_fingerprint.should eq tree.structural_fingerprint
    back.inline_macros[0].text_hash.should eq top_for.text_hash
    back.inline_macros[0].range.should eq top_for.range
    back.inline_macros[0].visibility.should eq Items::Visibility::Public
  end

  it "round-trips the indexed stdlib and this repository", tags: "slow" do
    root = File.expand_path("../..", __DIR__)
    project = Workspace::Project.detect(root)
    idx = Workspace::Index.new(project, VFS.new)
    idx.load
    trees = {} of String => Items::ItemTree
    idx.each_entry { |_, e| trees[e.path] = e.items }
    trees.size.should be > 100
    pack = round_trip(trees)
    trees.each do |path, t|
      back = pack.payload(path).not_nil!.tree
      back.fingerprint.should eq t.fingerprint
      same!(t, back, path)
    end
  end

  it "round-trips macro body_hash and conditional type-body mixins" do
    src = <<-CR
      macro emit(x)
        def out
          {{x}}
        end
      end

      class Box
        {% if flag?(:linux) %}
          include M
        {% else %}
          extend N
        {% end %}
      end
      CR
    tree = lower(src)
    emit = tree.items.find { |i| i.name == "emit" }.not_nil!
    emit.kind.macro?.should be_true
    emit.body_hash.should_not eq 0_u64
    box = tree.items.find { |i| i.name == "Box" }.not_nil!
    box.mixins.size.should eq 2
    box.mixins[0].path.should eq "M"
    box.mixins[0].extend.should be_false
    box.mixins[0].conditions.map(&.to_s).should eq ["flag?(:linux)"]
    box.mixins[1].path.should eq "N"
    box.mixins[1].extend.should be_true
    box.mixins[1].conditions.map(&.to_s).should eq ["!flag?(:linux)"]
    box.includes.should eq ["M"]
    box.extends.should eq ["N"]

    pack = round_trip({"/x/body.cr" => tree})
    back = pack.payload("/x/body.cr").not_nil!.tree
    same!(tree, back)
    back_emit = back.items.find { |i| i.name == "emit" }.not_nil!
    back_emit.body_hash.should eq emit.body_hash
    back_box = back.items.find { |i| i.name == "Box" }.not_nil!
    back_box.mixins.map { |m| {m.path, m.extend, m.order, m.range, m.conditions.map(&.to_s)} }.should eq(
      box.mixins.map { |m| {m.path, m.extend, m.order, m.range, m.conditions.map(&.to_s)} }
    )
    back.fingerprint.should eq tree.fingerprint
  end

  it "rejects corrupt, truncated and foreign packs" do
    bytes = Cache::Writer.new(Cache::PackKind::Stdlib, "k").tap do |w|
      w.add(Cache::FileMeta.new("/a.cr", 0_i64, 0_i64, 0_u64)) { |p| p.tree(lower("class A; end")) }
    end.to_slice
    Cache::Pack.new(bytes).kind.should eq Cache::PackKind::Stdlib

    flipped = bytes.dup
    flipped[flipped.size // 2] ^= 0xff_u8
    expect_raises(Cache::FormatError) { Cache::Pack.new(flipped) }
    expect_raises(Cache::FormatError) { Cache::Pack.new(bytes[0, bytes.size - 3]) }
    expect_raises(Cache::FormatError) { Cache::Pack.new(Bytes.new(0)) }
    expect_raises(Cache::FormatError) { Cache::Pack.new("not a pack at all, really".to_slice) }
  end

  it "writes atomically" do
    dir = File.tempname("clear-ls-pack")
    path = File.join(dir, "p.pack")
    w = Cache::Writer.new(Cache::PackKind::Local, "k")
    w.write(path)
    Cache::Pack.read(path).key.should eq "k"
    Dir.children(dir).should eq ["p.pack"]
    expect_raises(Cache::FormatError) { Cache::Pack.read(File.join(dir, "missing")) }
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
