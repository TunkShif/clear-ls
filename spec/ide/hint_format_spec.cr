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
  end

  it "closes nested generic brackets cleanly" do
    t = "Hash(String, Array(Foo | Bar | Baz))"
    IDE::HintFormat.cap(t, 25).should eq "Hash(String, Array(Foo | ...))"

    outer = "Foo(A | B) | Bar | Baz"
    IDE::HintFormat.cap(outer, 10).should eq "Foo(A | B) | ..."
    IDE::HintFormat.cap(outer, 16).should eq "Foo(A | B) | Bar | ..."
  end

  it "hard-cuts when no union boundary fits and still closes brackets" do
    IDE::HintFormat.cap("VeryLongModuleName::VeryLongClassName", 20).should eq "VeryLongModuleName::..."
    IDE::HintFormat.cap("Array(VeryLongModuleName::VeryLongClassName)", 20).should eq "Array(VeryLongModule...)"
    IDE::HintFormat.cap("Hash(String, Array(VeryLongClassName))", 25).should eq "Hash(String, Array(VeryLo...))"
  end

  it "ignores separators and brackets inside quoted named-tuple keys" do
    t = %{NamedTuple("a | (b": Int32, c: String) | Nil}
    IDE::HintFormat.cap(t, 20).should eq %{NamedTuple("a | (b":...)}
    IDE::HintFormat.cap(t, 38).should eq %{NamedTuple("a | (b": Int32, c: String) | ...}
  end
end
