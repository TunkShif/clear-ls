require "../spec_helper"

include ClearLS

describe IDE::HintFormat do
  it "leaves labels within max or when disabled untouched" do
    IDE::HintFormat.cap("Int32 | String", 14).should eq "Int32 | String"
    IDE::HintFormat.cap("Array(VeryLongTypeNameHere)", 0).should eq "Array(VeryLongTypeNameHere)"
    IDE::HintFormat.cap("Array(VeryLongTypeNameHere)", -5).should eq "Array(VeryLongTypeNameHere)"
  end

  it "cuts at the last union member boundary that fits and closes open brackets" do
    t = "Array(Marten::Middleware::Session.class | Marten::Middleware::CSRF.class)"
    IDE::HintFormat.cap(t, 45).should eq "Array(Marten::Middleware::Session.class | ...)"
    IDE::HintFormat.cap("Int32 | String | Float64", 14).should eq "Int32 | String | ..."
    IDE::HintFormat.cap("Int32 | String | Float64", 13).should eq "Int32 | ..."

    # Unions whose first member collapses structurally keep the union marker.
    u = "Tuple(ClearLS::Semantics::Site, ClearLS::Semantics::TypeId) | ClearLS::Semantics::Foo"
    IDE::HintFormat.cap(u, 30).should eq "Tuple(...) | ..."
  end

  it "closes nested generic brackets cleanly" do
    t = "Hash(String, Array(Foo | Bar | Baz))"
    IDE::HintFormat.cap(t, 25).should eq "Hash(String, Array(Foo | ...))"

    outer = "Foo(A | B) | Bar | BazQux"
    IDE::HintFormat.cap(outer, 10).should eq "Foo(A | B) | ..."
    IDE::HintFormat.cap(outer, 16).should eq "Foo(A | B) | Bar | ..."
  end

  it "hard-cuts when no structural boundary fits and still closes brackets" do
    IDE::HintFormat.cap("VeryLongModuleName::VeryLongClassName", 20).should eq "VeryLongModuleName::..."
    IDE::HintFormat.cap("Array(VeryLongModuleName::VeryLongClassName)", 20).should eq "Array(VeryLongModule...)"
    IDE::HintFormat.cap("Hash(String, Array(VeryLongClassName))", 25).should eq "Hash(String, Array(...))"
  end

  it "caps NamedTuple types at field boundaries or collapses when the first field overflows" do
    IDE::HintFormat.cap("NamedTuple(documentSymbolProvider: Bool, workspaceSymbolProvider: Bool)", 30)
      .should eq "NamedTuple(...)"
    IDE::HintFormat.cap("NamedTuple(name: String, kind: Int32, detail: String)", 30)
      .should eq "NamedTuple(name: String, ...)"
    # Does not descend into the first field when sibling fields would be hidden.
    IDE::HintFormat.cap("NamedTuple(range: NamedTuple(start: Int32, end: Int32), placeholder: String)", 30)
      .should eq "NamedTuple(...)"
    # Single-field NamedTuple can collapse its inner container cleanly.
    IDE::HintFormat.cap("NamedTuple(changes: Hash(String, Array(NamedTuple(range: Int32, newText: String))))", 30)
      .should eq "NamedTuple(changes: Hash(...))"
    IDE::HintFormat.cap("Array(NamedTuple(range: NamedTuple(start: Int32), target: String))", 30)
      .should eq "Array(NamedTuple(...))"
  end

  it "ignores separators and brackets inside quoted named-tuple keys" do
    t = %{NamedTuple("a | (b": Int32, c: String) | String}
    IDE::HintFormat.cap(t, 20).should eq "NamedTuple(...) | ..."
    IDE::HintFormat.cap(t, 38).should eq %{NamedTuple("a | (b": Int32, c: String) | ...}

    comma_key = %{NamedTuple("a, b": Int32, c: String)}
    IDE::HintFormat.cap(comma_key, 22).should eq "NamedTuple(...)"

    escaped_and_utf8 = %{NamedTuple("x\\"(é": Int32, otherFieldNameLong: String)}
    IDE::HintFormat.cap(escaped_and_utf8, 30).should eq %{NamedTuple("x\\"(é": Int32, ...)}
  end

  it "caps Tuple, Proc, and multi-arg generic types at member boundaries" do
    IDE::HintFormat.cap("Tuple(ClearLS::Types::TyId, String)?", 30)
      .should eq "Tuple(ClearLS::Types::TyId, ...)?"
    IDE::HintFormat.cap("Tuple(VeryLongFirst | VeryLongSecond, Int32, String)", 30)
      .should eq "Tuple(...)"
    IDE::HintFormat.cap("Proc(Int32, Int32, (Array(String | ClearLS::Syntax::Node) | Nil))", 30)
      .should eq "Proc(Int32, Int32, ...)"
    IDE::HintFormat.cap("Proc(ClearLS::Semantics::Key, ClearLS::Semantics::Entry, Nil)?", 30)
      .should eq "Proc(ClearLS::Semantics::Key, ...)?"
    IDE::HintFormat.cap("Hash(ClearLS::FileId, ClearLS::FileState)", 30)
      .should eq "Hash(ClearLS::FileId, ...)"
    IDE::HintFormat.cap("Hash(String, Hash(String, Array(ClearLS::Compiler::Problem)))", 30)
      .should eq "Hash(String, Hash(String, ...))"
  end

  it "preserves outer nilable and metaclass suffixes when there is no top-level union" do
    IDE::HintFormat.cap("Array(String | ClearLS::Syntax::Node)?", 30)
      .should eq "Array(String | ...)?"
    IDE::HintFormat.cap("(Marten::Middleware::Session | Marten::Middleware::CSRF).class", 45)
      .should eq "(Marten::Middleware::Session | ...).class"
    IDE::HintFormat.cap("Array(VeryLongModule::VeryLongClass).class", 30)
      .should eq "Array(VeryLongModule::Ve...).class"
    IDE::HintFormat.cap("VeryLongModuleName::VeryLongClassName.class", 20)
      .should eq "VeryLongModuleName::..."
    IDE::HintFormat.cap("VeryLongFirstComponent | VeryLongSecondComponent?", 25)
      .should eq "VeryLongFirstComponent | ..."
  end

  it "returns text unchanged when capping would not shorten it" do
    IDE::HintFormat.cap("Foo(A | B) | Bar | Baz", 16).should eq "Foo(A | B) | Bar | Baz"
    IDE::HintFormat.cap("Array(ClearLS::IDE::SymbolInfo)", 30).should eq "Array(ClearLS::IDE::SymbolInfo)"
    IDE::HintFormat.cap("NamedTuple(data: Array(UInt32))", 30).should eq "NamedTuple(data: Array(UInt32))"
    IDE::HintFormat.cap("ClearLS::Types::CallResolution?", 30).should eq "ClearLS::Types::CallResolution?"
  end

  it "handles very small max values and malformed types cleanly" do
    IDE::HintFormat.cap("(A | B).class", 1).should eq "(...)"
    IDE::HintFormat.cap("NamedTuple(a: Int32, b: String)", 5).should eq "Named..."
    IDE::HintFormat.cap("Int32?", 1).should eq "...?"
    IDE::HintFormat.cap("Array[VeryLongTypeNameHere]", 10).should eq "Array[Very...]"
    IDE::HintFormat.cap("Array(VeryLongTypeName", 10).should eq "Array(Very...)"
  end

  it "shortens shared lexical namespace prefixes while respecting shadowing" do
    src = <<-CR
      module Parent
        struct Node
        end

        module Other
          struct Item
          end
        end

        module Child
          struct Leaf
          end
        end

        module Shadowed
          struct Node
          end
        end

        alias MyId = Int32

        module ConstShadowed
          Node = 1
        end

        class GenericBox(Node)
        end

        module AliasShadowed
          alias MyId = Int32
        end
      end

      module Unrelated
        struct Thing
        end
      end
      CR
    tree = Syntax::Parser.new.parse(src)
    map = Semantics::DefMap.new
    map.add_file(FileId.new(0_u32), Items::Lower.lower(tree))

    child = map.lookup_path("::Parent::Child").not_nil!
    shadowed = map.lookup_path("::Parent::Shadowed").not_nil!
    const_shadowed = map.lookup_path("::Parent::ConstShadowed").not_nil!
    generic_box = map.lookup_path("::Parent::GenericBox").not_nil!
    alias_shadowed = map.lookup_path("::Parent::AliasShadowed").not_nil!

    # Same ancestor, same module, and sibling submodule.
    IDE::HintFormat.shorten("Parent::Node", map, child).should eq "Node"
    IDE::HintFormat.shorten("Parent::Child::Leaf", map, child).should eq "Leaf"
    IDE::HintFormat.shorten("Parent::Other::Item", map, child).should eq "Other::Item"
    IDE::HintFormat.shorten("Unrelated::Thing", map, child).should eq "Unrelated::Thing"

    # Compound types shorten recursively.
    IDE::HintFormat.shorten("Array(Parent::Node?)", map, child).should eq "Array(Node?)"
    IDE::HintFormat.shorten("Parent::Node | Parent::Other::Item", map, child).should eq "Node | Other::Item"
    IDE::HintFormat.shorten("NamedTuple(n: Parent::Node, l: Parent::Child::Leaf)", map, child)
      .should eq "NamedTuple(n: Node, l: Leaf)"
    IDE::HintFormat.shorten("Parent::Node.class", map, child).should eq "Node.class"

    # Shadowing by a type, constant, type parameter, or same-target alias preserves full qualification.
    IDE::HintFormat.shorten("Parent::Node", map, shadowed).should eq "Parent::Node"
    IDE::HintFormat.shorten("Parent::Shadowed::Node", map, shadowed).should eq "Node"
    IDE::HintFormat.shorten("Parent::Node", map, const_shadowed).should eq "Parent::Node"
    IDE::HintFormat.shorten("Parent::Node", map, generic_box).should eq "Parent::Node"
    IDE::HintFormat.shorten("Parent::MyId", map, alias_shadowed).should eq "Parent::MyId"
    IDE::HintFormat.shorten("Parent::AliasShadowed::MyId", map, alias_shadowed).should eq "MyId"

    # Top-level scope leaves types untouched.
    IDE::HintFormat.shorten("Parent::Node", map, Semantics::DefMap::PROGRAM).should eq "Parent::Node"
  end
end
