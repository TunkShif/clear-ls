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

      def initialize(@z : Int32 = 3)
        @lazy ||= 1
        @m1, @m2 = 1, "a"
      end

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
    box.macro_calls.map(&.builtin).should eq [true, false]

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

    Cache::SCHEMA.should eq 9_u32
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

  it "round-trips persisted expansions including span kinds, virtual sentinel, reads, and raw trees" do
    dir = File.tempname("clear-ls-exp-pack")
    path = File.join(dir, "stdlib.expansions.pack")
    tree = lower("def gen(x : Int32) : String\n  x.to_s\nend")
    key1 = Cache::PersistedExpansionKey.new(
      macro_path: "macros.cr",
      macro_range: TextRange.new(10_u32, 80_u32),
      macro_fingerprint: 0x11223344_u64,
      call_path: "user.cr",
      call_range: TextRange.new(5_u32, 25_u32),
      call_text_hash: 0x55667788_u64,
      scope_full_name: "Foo::Bar",
      owner_kind: Items::ItemKind::Class.value.to_u8,
    )
    entry1a = Cache::PersistedExpansionEntry.new(
      text: "def gen(x : Int32) : String\n  x.to_s\nend",
      span_map: Cache::PersistedSpanMap.new(
        call_path: "user.cr",
        call_range: TextRange.new(5_u32, 25_u32),
        segments: [
          Cache::PersistedSpanSegment.new(0_u32, 10_u32, "macros.cr", 20_u32, 30_u32, Macros::SpanKind::MacroDef, false),
          Cache::PersistedSpanSegment.new(10_u32, 20_u32, "user.cr", 10_u32, 20_u32, Macros::SpanKind::Exact, true),
          Cache::PersistedSpanSegment.new(20_u32, 30_u32, nil, 0_u32, 10_u32, Macros::SpanKind::CallSite, false),
        ],
      ),
      raw_fingerprint: tree.fingerprint,
      skipped_file: false,
      reads: [
        Cache::PersistedRead.flag("linux", true),
        Cache::PersistedRead.version("1.15.0"),
      ],
      raw_tree: tree,
    )
    entry1b = Cache::PersistedExpansionEntry.new(
      text: "",
      span_map: Cache::PersistedSpanMap.new(
        call_path: nil,
        call_range: TextRange.new(5_u32, 25_u32),
        segments: [] of Cache::PersistedSpanSegment,
      ),
      raw_fingerprint: 0_u64,
      skipped_file: true,
      reads: [
        Cache::PersistedRead.flag("linux", false),
        Cache::PersistedRead.version(nil),
      ],
      raw_tree: nil,
    )

    entries = {key1 => [entry1a, entry1b]}
    Cache::Pack.write_expansions(path, "stdlib-1.15.0-abc", entries)
    Dir.children(dir).should eq ["stdlib.expansions.pack"]

    back = Cache::Pack.read_expansions(path, expected_key: "stdlib-1.15.0-abc")
    back.size.should eq 1
    variants = back[key1]
    variants.size.should eq 2

    v0 = variants[0]
    v0.text.should eq entry1a.text
    v0.span_map.should eq entry1a.span_map
    v0.span_map.segments[2].path.should be_nil
    v0.span_map.segments[1].from_yield.should be_true
    v0.raw_fingerprint.should eq tree.fingerprint
    v0.skipped_file.should be_false
    v0.reads.should eq entry1a.reads
    same!(tree, v0.raw_tree.not_nil!)

    v1 = variants[1]
    v1.text.should eq ""
    v1.span_map.call_path.should be_nil
    v1.raw_fingerprint.should eq 0_u64
    v1.skipped_file.should be_true
    v1.reads.should eq entry1b.reads
    v1.raw_tree.should be_nil
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "rejects corrupt, wrong-kind, wrong-schema, wrong-build-key, and wrong-key expansion packs" do
    key = Cache::PersistedExpansionKey.new(
      "m.cr", TextRange.new(0_u32, 5_u32), 1_u64,
      "c.cr", TextRange.new(0_u32, 5_u32), 2_u64,
      "", 0xFF_u8,
    )
    entry = Cache::PersistedExpansionEntry.new(
      "def a; end",
      Cache::PersistedSpanMap.new("c.cr", TextRange.new(0_u32, 5_u32), [] of Cache::PersistedSpanSegment),
      3_u64, false, [] of Cache::PersistedRead, nil,
    )
    w = Cache::Writer.new(Cache::PackKind::Expansions, "pack-k")
    w.add(Cache::FileMeta.new("expansions", 0_i64, 0_i64, 0_u64)) { |p| p.expansions({key => [entry]}) }
    bytes = w.to_slice

    Cache::Pack.read_expansions_bytes(bytes, expected_key: "pack-k").size.should eq 1

    # Wrong expected_key
    expect_raises(Cache::FormatError) { Cache::Pack.read_expansions_bytes(bytes, expected_key: "other-k") }

    # Corrupt checksum
    flipped = bytes.dup
    flipped[flipped.size // 2] ^= 0xff_u8
    expect_raises(Cache::FormatError) { Cache::Pack.read_expansions_bytes(flipped, expected_key: "pack-k") }

    # Wrong PackKind (Stdlib instead of Expansions)
    wrong_kind = Cache::Writer.new(Cache::PackKind::Stdlib, "pack-k").tap do |sw|
      sw.add(Cache::FileMeta.new("expansions", 0_i64, 0_i64, 0_u64)) { |p| p.expansions({key => [entry]}) }
    end.to_slice
    expect_raises(Cache::FormatError) { Cache::Pack.read_expansions_bytes(wrong_kind, expected_key: "pack-k") }

    # Wrong schema with valid checksum
    old_schema_body = bytes[0, bytes.size - 8].dup
    IO::ByteFormat::LittleEndian.encode(7_u32, old_schema_body[4, 4])
    old_schema_io = IO::Memory.new
    old_schema_io.write(old_schema_body)
    old_schema_io.write_bytes(StableHash.hash(old_schema_body), IO::ByteFormat::LittleEndian)
    expect_raises(Cache::FormatError) { Cache::Pack.read_expansions_bytes(old_schema_io.to_slice, expected_key: "pack-k") }

    # Wrong build_key with valid checksum
    foreign_io = IO::Memory.new
    foreign_io.write(Cache::MAGIC)
    foreign_io.write_bytes(Cache::SCHEMA, IO::ByteFormat::LittleEndian)
    fake_bk = "0.0.0+foreign"
    foreign_io.write_bytes(fake_bk.bytesize.to_u32, IO::ByteFormat::LittleEndian)
    foreign_io << fake_bk
    foreign_io.write_byte(Cache::PackKind::Expansions.value)
    pk = "pack-k"
    foreign_io.write_bytes(pk.bytesize.to_u32, IO::ByteFormat::LittleEndian)
    foreign_io << pk
    foreign_io.write_bytes(0_u32, IO::ByteFormat::LittleEndian) # 0 strings
    foreign_io.write_bytes(0_u32, IO::ByteFormat::LittleEndian) # 0 files
    foreign_body = foreign_io.to_slice
    foreign_io.write_bytes(StableHash.hash(foreign_body), IO::ByteFormat::LittleEndian)
    expect_raises(Cache::FormatError) { Cache::Pack.read_expansions_bytes(foreign_io.to_slice, expected_key: "pack-k") }
  end
end
