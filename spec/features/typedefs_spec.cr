require "../support/feature_client"

# A `lib` typedef acts as a subtype of its target (as in the compiler:
# `self` is the typedef, and it matches the target's restrictions).
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    require "./gen"

    lib LibX
      alias Int = Int32
      type Handle = Void*
      type HandleP = Void**
      type Sem = Int
      type Buf = UInt8[4]
      type Cb = Int32 -> Void
      type Sem2 = Sem
    end

    def take(x : Int32)
      x
    end

    h = uninitialized LibX::Handle
    hp = uninitialized LibX::HandleP
    s = uninitialized LibX::Sem
    b = uninitialized LibX::Buf
    s2 = uninitialized LibX::Sem2
    cb = uninitialized LibX::Cb
    called = cb.call(1)
    argc = cb.arity
    nul = h.null?
    addr = h.address
    inner = hp.value
    sum = s + 1
    wide = s.to_i64
    elem = b[0]
    size = b.size
    taken = take(s)
    wide2 = s2.to_i64
    if s.is_a?(Int32)
      narrowed = s
    end
    h.
    nil
    CR
  "src/gen.cr" => "# generated\n",
}

describe ClearLS::Semantics::DefMap do
  it "writes a typedef's target in Crystal form" do
    t = ->(s : String) { ClearLS::Semantics::DefMap.typedef_target(s) }
    t.call("Int").should eq "Int"
    t.call("Void*").should eq "Pointer(Void)"
    t.call("Void**").should eq "Pointer(Pointer(Void))"
    t.call("UInt64[4]").should eq "StaticArray(UInt64, 4)"
    t.call("UInt8[4][2]").should eq "StaticArray(StaticArray(UInt8, 4), 2)"
    t.call("UInt8[4]*").should eq "Pointer(StaticArray(UInt8, 4))"
    t.call("Char*[2]").should eq "StaticArray(Pointer(Char), 2)"
    t.call("Int32, Void* -> Int32*").should eq "Proc(Int32, Pointer(Void), Pointer(Int32))"
    t.call("-> Void").should eq "Proc(Void)"
    t.call("(Int32 -> Void)*").should eq "Pointer(Proc(Int32, Void))"
  end
end

describe "lib typedefs" do
  it "types calls through the target type, with self as the typedef", tags: "slow" do
    c = FeatureClient.new(APP, real_stdlib: true)
    begin
      c.open("src/app.cr")
      {"nul" => "Bool", "addr" => "UInt64", "inner" => "Pointer(Void)", "sum" => "LibX::Sem",
       "wide" => "Int64", "elem" => "UInt8", "size" => "Int32", "taken" => "LibX::Sem",
       "wide2" => "Int64", "narrowed" => "LibX::Sem", "called" => "Void", "argc" => "Int32"}.each do |name, type|
        c.hover!("src/app.cr", "#{name} = ").should contain "#{name} : #{type}\n"
      end
      c.hover!("src/app.cr", "null?").should contain "def Pointer#null?() : Bool"
      c.locations("textDocument/definition", "src/app.cr", "null?").map { |l| File.basename(l.path) }.should eq ["pointer.cr"]
      labels = c.completion_items("src/app.cr", c.pos("src/app.cr", "h.\n", 2)).map(&.["label"].as_s)
      labels.should contain "null?"
      labels.should contain "address"
    ensure
      c.try(&.cleanup)
    end
  end

  it "skips compiler facts owned by a typedef; the target's reach it", tags: "slow" do
    {"LibX::Sem" => false, "Int32" => true}.each do |owner, listed|
      c = FeatureClient.new(APP, real_stdlib: true)
      begin
        file = File.join(c.root, "src/gen.cr")
        c.server.index.stdlib_facts = ClearLS::Workspace::CompilerFacts.new([
          ClearLS::Compiler::Exporter::MethodFact.new(owner, false, "public", file, 1, 1, "zzz_gen() : Int32"),
        ])
        u = c.open("src/app.cr")
        r = c.request("textDocument/completion", {textDocument: {uri: u}, position: c.pos("src/app.cr", "s.to_i64", 2)})
        r["items"].as_a.map(&.["label"].as_s).includes?("zzz_gen").should eq listed
      ensure
        c.try(&.cleanup)
      end
    end
  end
end
