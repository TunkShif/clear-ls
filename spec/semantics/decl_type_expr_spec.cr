require "../spec_helper"
require "../../src/clear_ls/semantics/decl_host"

include ClearLS
include ClearLS::Semantics

private def build_type_expr_map(src : String) : DefMap
  map = DefMap.new
  tree = Syntax::Parser.new.parse(src)
  map.add_file(FileId.new(0_u32), Items::Lower.lower(tree))
  map
end

# Unit specs for DeclTypeExpr and ResolvedType (#33).
describe DeclTypeExpr do
  sample_src = <<-CR
    class Object; end
    struct Value < Object; end
    struct Nil < Value; end
    struct Pointer(T); end
    struct Union(*T); end
    struct Tuple(*T); end
    struct NamedTuple(**T); end
    struct Proc(*T); end
    struct StaticArray(T, N); end
    struct Int32 < Value; end
    struct Bool < Value; end
    class String; end
    class Array(T); end
    class Hash(K, V); end
    class Box(T)
      alias MaybeT = T?
    end
    class Parent; end
    class Child1 < Parent; end
    class Child2 < Parent; end

    alias ValueUnion = String | Int32 | Nil
    alias MyArr = Array
    alias RecArray = Int32? | Array(RecArray)
    alias DirectA = DirectB
    alias DirectB = DirectA
    alias SelfLoop = Int32 | SelfLoop
    alias BadAlias = Missing | Int32

    module Outer
      class Item; end
      alias ItemPtr = Item*
    end
    CR

  it "parses nilable, pointer, metaclass, union, and generic type expressions" do
    map = build_type_expr_map(sample_src)

    DeclTypeExpr.parse("Int32?", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "(Int32 | Nil)"
    DeclTypeExpr.parse("String?", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "(String | Nil)"
    DeclTypeExpr.parse("Int32*", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "Pointer(Int32)"
    DeclTypeExpr.parse("Int32**", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "Pointer(Pointer(Int32))"
    DeclTypeExpr.parse("Int32*?", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "(Pointer(Int32) | Nil)"
    DeclTypeExpr.parse("Int32?*", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "Pointer(Int32 | Nil)"
    DeclTypeExpr.parse("(Int32 | String)?", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "(Int32 | String | Nil)"
    DeclTypeExpr.parse("(Int32 | String).class", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "(Int32 | String).class"
    DeclTypeExpr.parse("Array(String)", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "Array(String)"
    DeclTypeExpr.parse("Array(Int32?)", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "Array(Int32 | Nil)"
    DeclTypeExpr.parse("Hash(String, Array(Int32)?)", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "Hash(String, Array(Int32) | Nil)"
    DeclTypeExpr.parse("Outer::ItemPtr", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "Pointer(Outer::Item)"
    DeclTypeExpr.parse("MyArr(String)", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "Array(String)"
  end

  it "normalizes unions alphabetically with Nil last and collapses singletons" do
    map = build_type_expr_map(sample_src)

    u1 = DeclTypeExpr.parse("Nil | String | Int32 | String", map, DefMap::PROGRAM).not_nil!
    u2 = DeclTypeExpr.parse("Int32 | (String | Nil)", map, DefMap::PROGRAM).not_nil!
    u1.to_s(map).should eq "(Int32 | String | Nil)"
    (u1 == u2).should be_true
    u1.digest(map).should eq u2.digest(map)

    pair = DeclTypeExpr.parse("Child2 | Child1", map, DefMap::PROGRAM).not_nil!
    pair.to_s(map).should eq "(Child1 | Child2)"
    pair.is_a?(ResolvedUnion).should be_true

    DeclTypeExpr.parse("Int32 | Int32", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "Int32"
    DeclTypeExpr.parse("Nil?", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "Nil"
    DeclTypeExpr.parse("Union(String, Int32)", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "(Int32 | String)"
    DeclTypeExpr.parse("Union(Int32)", map, DefMap::PROGRAM).not_nil!.to_s(map).should eq "Int32"
  end

  it "normalizes identity generic instantiation and handles recursive vs cyclic aliases" do
    map = build_type_expr_map(sample_src)
    box_id = map.lookup_path("Box").not_nil!
    rec_id = map.lookup_path_raw("RecArray").not_nil!

    bare_box = DeclTypeExpr.parse("Box", map, box_id).not_nil!
    param_box = DeclTypeExpr.parse("Box(T)", map, box_id).not_nil!
    (bare_box == param_box).should be_true
    bare_box.digest(map).should eq param_box.digest(map)

    maybe_t = DeclTypeExpr.parse("Box::MaybeT", map, box_id).not_nil!
    maybe_t.to_s(map).should eq "(T | Nil)"
    maybe_t.nilable?(map).should be_true

    rec_top = DeclTypeExpr.parse("RecArray", map, DefMap::PROGRAM).not_nil!
    rec_top.to_s(map).should eq "(Array(RecArray) | Int32 | Nil)"
    rec_top.nilable?(map).should be_true

    rec_wrapped = DeclTypeExpr.parse("Array(RecArray)", map, DefMap::PROGRAM).not_nil!
    rec_wrapped.to_s(map).should eq "Array(RecArray)"
    inner = rec_wrapped.as(ResolvedNamed).type_args.not_nil!.first
    inner.nilable?(map).should be_true

    expanded = DeclTypeExpr.expand_alias(map, rec_id).not_nil!
    expanded.to_s(map).should eq "(Array(RecArray) | Int32 | Nil)"

    # Digest distinguishes nominal recursive alias target edits
    before_digest = rec_wrapped.digest(map)
    site = map[rec_id].sites[0]
    edited_item = Items::Item.new(site.item.kind, site.item.name, site.item.range, site.item.name_range, detail: "Int32 | Array(RecArray)")
    map[rec_id].sites[0] = Site.new(site.file, edited_item)
    DeclTypeExpr.parse("Array(RecArray)", map, DefMap::PROGRAM).not_nil!.digest(map).should_not eq before_digest
  end

  it "reports nilable? accurately on Nil, Value, Object, unions, and metaclasses" do
    map = build_type_expr_map(sample_src)

    DeclTypeExpr.parse("Nil", map, DefMap::PROGRAM).not_nil!.nilable?(map).should be_true
    DeclTypeExpr.parse("Value", map, DefMap::PROGRAM).not_nil!.nilable?(map).should be_true
    DeclTypeExpr.parse("Object", map, DefMap::PROGRAM).not_nil!.nilable?(map).should be_true
    DeclTypeExpr.parse("Int32", map, DefMap::PROGRAM).not_nil!.nilable?(map).should be_false
    DeclTypeExpr.parse("ValueUnion", map, DefMap::PROGRAM).not_nil!.nilable?(map).should be_true
    DeclTypeExpr.parse("Int32 | Object", map, DefMap::PROGRAM).not_nil!.nilable?(map).should be_true
    DeclTypeExpr.parse("Nil.class", map, DefMap::PROGRAM).not_nil!.nilable?(map).should be_false
    DeclTypeExpr.parse("(Int32 | Nil).class", map, DefMap::PROGRAM).not_nil!.nilable?(map).should be_false
  end

  it "fails closed on unsupported syntax, variadics, wrong arity, and direct cycles" do
    map = build_type_expr_map(sample_src)
    box_id = map.lookup_path("Box").not_nil!

    [
      "",
      "   ",
      "Array()",
      "Array(Int32, String)",
      "Int32(String)",
      "StaticArray(Int32, 8)",
      "Tuple(Int32)",
      "Tuple(Int32, String)",
      "NamedTuple(a: Int32)",
      "Proc(Int32, String)",
      "Int32 -> String",
      "{Int32, String}",
      "{a: Int32}",
      "typeof(1)",
      "self",
      "_",
      "DirectA",
      "Array(DirectA)",
      "SelfLoop",
      "Array(SelfLoop)",
      "BadAlias",
      "Missing?",
      "Int32 | Missing",
      "Array(String).class.class",
      "Array(String) trailing",
    ].each do |bad|
      DeclTypeExpr.parse(bad, map, DefMap::PROGRAM).should be_nil, "expected nil for #{bad.inspect}"
    end

    DeclTypeExpr.parse("T.class", map, box_id).should be_nil
  end

  it "resolves self and generic types containing self inside a type scope" do
    map = build_type_expr_map(sample_src)
    parent_id = map.lookup_path("Parent").not_nil!

    DeclTypeExpr.parse("self", map, parent_id).not_nil!.to_s(map).should eq "Parent"
    DeclTypeExpr.parse("Array(self)", map, parent_id).not_nil!.to_s(map).should eq "Array(Parent)"
    DeclTypeExpr.parse("Hash(String, self)", map, parent_id).not_nil!.to_s(map).should eq "Hash(String, Parent)"
    DeclTypeExpr.parse("self?", map, parent_id).not_nil!.to_s(map).should eq "(Parent | Nil)"
  end
end
