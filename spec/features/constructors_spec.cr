require "../support/feature_client"
require "../support/prelude"

# Constructors: what `new` returns, against the compiler's `typeof`
# (Crystal 1.22).
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    class B
      def initialize(@x : Int32)
      end

      def self.new(x : Int32)
        "custom"
      end
    end

    class E
      def self.new(x : Int32)
        "not an E"
      end
    end

    class W
      def initialize(@x : Int32)
      end

      def self.new(s : String)
        new(s.size)
      end
    end

    class R
      def self.new
        raise "no"
      end
    end

    class Holder
      @w = W.new("a")
      @e = E.new(1)

      def w
        @w
      end

      def e
        @e
      end
    end

    B_CONST = B.new(1)
    W_CONST = W.new("a")
    b = B.new(1)
    e = E.new(1)
    w1 = W.new("abc")
    w2 = W.new(3)
    r = R.new
    hw = Holder.new.w
    he = Holder.new.e
    CR
}

# Stdlib `self.new` bodies end in `new(...)` or build the instance in
# other ways; they keep giving the instance.
private STDLIB_APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    f = File.new("x")
    a = Array.new(3) { "x" }
    s = String.new(Bytes.new(2))
    p = Pointer(Void).new(0_u64)
    FILE = File.new("x")
    CR
}

# The rules of the compiler's constructors: `initialize` gives a `new`
# with the same params; a subclass without one takes its parent's, one
# with its own hides them; no `initialize` anywhere gives `new()`.
private TABLE_APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    class Foo
    end

    class A
      # Makes an A.
      def initialize(@x : Int32)
      end

      def self.new(s : String)
        new(s.size)
      end
    end

    class Bar
      def initialize(@foo : Foo)
      end
    end

    class C
      def initialize(x : Int32)
      end
    end

    class D < C
    end

    class D2 < C
      def initialize(s : String)
      end
    end

    class E
      def self.new(x : Int32)
        "not an E"
      end
    end

    class G
      private def initialize
      end
    end

    class Same
      def initialize(@x : Int32)
      end

      def self.new(x : Int32)
        "replaced"
      end
    end

    class MyBox(T)
      def initialize(@v : T)
      end
    end

    class O
      def initialize(@n : Int32)
      end

      def initialize(s : String)
        @n = s.size
      end
    end

    record P1, x : Int32, flag : Bool = false

    a = A.new(1)
    bar = Bar.new(Foo.new)
    d = D.new(5)
    d2 = D2.new("s")
    e0 = E.new
    e1 = E.new(1)
    same = Same.new(1)
    box = MyBox.new(1)
    g = G.new
    o = O.new("s")
    p1 = P1.new(1, flag: true)

    def pick(flag : Bool)
      klass = flag ? A : C
      k = klass.new(1)
    end
    CR
}

private def new_detail(c : FeatureClient, recv : String) : String?
  items = c.completion_items("src/app.cr", c.pos("src/app.cr", " #{recv}.new", recv.size + 2))
  items.find(&.["label"].== "new").try(&.["detail"].as_s)
end

describe "constructors" do
  it "complete new with each constructor of the type" do
    with_client(TABLE_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      new_detail(c, "A").should eq "new(s : String)  (+1 overloads)"
      new_detail(c, "Bar").should eq "new(foo : Foo)"
      new_detail(c, "D").should eq "new(x : Int32)"
      new_detail(c, "D2").should eq "new(s : String)"
      new_detail(c, "E").should eq "new(x : Int32)  (+1 overloads)"
      new_detail(c, "Same").should eq "new(x : Int32)"
      new_detail(c, "MyBox").should eq "new(v : T)"
      # A private `initialize` gives a private `new`.
      new_detail(c, "G").should be_nil
    end
  end

  it "hover new as the constructor it calls" do
    with_client(TABLE_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "A.new(1", 2).should eq "```crystal\ndef A.new(x : Int32) : A\n```\n\ngenerated from `A#initialize`\n\nMakes an A."
      c.hover!("src/app.cr", "Bar.new(Foo", 4).should start_with "```crystal\ndef Bar.new(foo : Foo) : Bar\n```"
      # From the parent's `initialize`: the type is the receiver.
      c.hover!("src/app.cr", "D.new(5", 2).should eq "```crystal\ndef D.new(x : Int32) : D\n```\n\ngenerated from `C#initialize`"
      c.hover!("src/app.cr", "MyBox.new(1", 6).should start_with "```crystal\ndef MyBox(Int32).new(v : T) : MyBox(Int32)\n```"
      c.hover!("src/app.cr", "O.new(\"s", 2).should start_with "```crystal\ndef O.new(s : String) : O\n```"
      c.hover!("src/app.cr", "P1.new(1", 3).should start_with "```crystal\ndef P1.new(x : Int32, flag : Bool = false) : P1\n```"
      # A hand-written `self.new` is shown as written.
      c.hover!("src/app.cr", "E.new\n", 2).should eq "```crystal\ndef E.new() : E\n```\n\ngenerated (no `initialize`)"
      c.hover!("src/app.cr", "Same.new(1", 5).should start_with "```crystal\ndef Same.new(x : Int32)\n```\n\n→ `String`"
    end
  end

  it "give signature help and definition for each constructor" do
    with_client(TABLE_APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      labels = ->(needle : String) do
        sig = c.request("textDocument/signatureHelp", {textDocument: {uri: u}, position: c.pos("src/app.cr", needle, needle.size)})
        sig["signatures"].as_a.map(&.["label"].as_s)
      end
      labels.call("A.new(").should eq ["new(s : String)", "new(x : Int32)"]
      labels.call("O.new(").should eq ["new(n : Int32)", "new(s : String)"]
      labels.call("E.new(").should eq ["new(x : Int32)", "new()"]
      sig = c.request("textDocument/signatureHelp", {textDocument: {uri: u}, position: c.pos("src/app.cr", "flag: ", 6)})
      sig["signatures"][0]["label"].as_s.should eq "new(x : Int32, flag : Bool = false)"
      sig["signatures"][0]["documentation"]["value"].as_s.should eq "generated from `P1#initialize`"
      sig["activeParameter"].as_i.should eq 1
      # Definition: the `initialize` the `new` comes from.
      c.locations("textDocument/definition", "src/app.cr", "Bar.new(Foo", 4).map(&.line).should eq [15]
      c.locations("textDocument/definition", "src/app.cr", "D.new(5", 2).map(&.line).should eq [20]
      c.locations("textDocument/definition", "src/app.cr", "A.new(1", 2).map(&.line).should eq [6]
    end
  end

  it "type new from the constructor it calls" do
    with_client(TABLE_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      {"a" => "A", "bar" => "Bar", "d" => "D", "d2" => "D2", "e0" => "E", "same" => "String",
       "box" => "MyBox(Int32)"}.each do |name, type|
        c.hover!("src/app.cr", "#{name} = ").should contain "#{name} : #{type}\n"
      end
      # Each member of a metaclass union calls its own constructor.
      c.hover!("src/app.cr", "k = ").should match /k : (A \| C|C \| A)\n/
    end
  end

  it "type a hand-written self.new by its body" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      {"b" => "String", "e" => "String", "w1" => "W", "w2" => "W", "r" => "NoReturn", "hw" => "W", "he" => "String"}.each do |name, type|
        c.hover!("src/app.cr", "#{name} = ").should contain "#{name} : #{type}\n"
      end
      c.hover!("src/app.cr", "B_CONST").should start_with "```crystal\nB_CONST : String\n```"
      c.hover!("src/app.cr", "W_CONST").should start_with "```crystal\nW_CONST : W\n```"
      c.hover!("src/app.cr", "    @e\n", 4).should contain "@e : String\n"
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: c.uri("src/app.cr")}, range: {start: {line: 0, character: 0}, end: {line: 65, character: 0}}})
      got = hints.as_a.map { |h| {h["position"]["line"].as_i, h["label"].as_s} }
      got.should contain({c.pos("src/app.cr", "@e = E.new(1)")[:line], " : String"})
    end
  end

  it "infers class-level ivar, cvar, accessor, and record initializers" do
    files = {
      "src/app.cr" => <<-CR,
        class E
          def self.new(x : Int32)
            "not an E"
          end
        end

        class Boxed
          @xs = [1, 2]
          @v = make_v
          @@c = E.new(1)
          @k = E
          property prop_e = E.new(1)

          def self.make_v
            "from_class"
          end

          def values
            {@xs, @v, @@c, @k, @prop_e}
          end
        end

        record Rec, val = E.new(1), item = make_inst

        struct Rec
          def make_inst
            [1]
          end

          def read
            {@val, @item}
          end
        end

        class Cycle
          @a = get_a
          @x = @y
          @y = @x

          def get_a
            @a
          end

          def read
            {@a, @x, @y}
          end
        end

        bx = Boxed.new
        pe = bx.prop_e
        rc = Rec.new
        rv = rc.val
        CR
    }
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      c.hover!("src/app.cr", "@xs,").should contain "@xs : Array(Int32)"
      c.hover!("src/app.cr", "@v,").should contain "@v : String"
      c.hover!("src/app.cr", "@@c,").should contain "@@c : String"
      c.hover!("src/app.cr", "@k,").should contain "@k : E.class"
      c.hover!("src/app.cr", "@prop_e}").should contain "@prop_e : String"
      c.hover!("src/app.cr", "property prop_e").should contain "def Boxed#prop_e() : String"
      c.hover!("src/app.cr", "pe = ").should contain "pe : String"
      c.hover!("src/app.cr", "@val,").should contain "@val : String"
      c.hover!("src/app.cr", "@item}").should contain "@item : Array(Int32)"
      c.hover!("src/app.cr", "rv = ").should contain "rv : String"
      # Cyclic initializers terminate cleanly with unknown type.
      c.hover!("src/app.cr", "@a,").should eq "```crystal\n@a\n```\n\ninstance variable of `Cycle`"
      c.hover!("src/app.cr", "@x,").should eq "```crystal\n@x\n```\n\ninstance variable of `Cycle`"
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 60, character: 0}}})
      got = hints.as_a.map { |h| {h["position"]["line"].as_i, h["label"].as_s} }
      got.should contain({c.pos("src/app.cr", "property prop_e")[:line], " : String"})
      got.should contain({c.pos("src/app.cr", "@@c =")[:line], " : String"})
    end
  end

  it "keep the instance type of stdlib constructors", tags: "slow" do
    c = FeatureClient.new(STDLIB_APP, real_stdlib: true)
    begin
      c.open("src/app.cr")
      {"f" => "File", "a" => "Array(String)", "s" => "String", "p" => "Pointer(Void)"}.each do |name, type|
        c.hover!("src/app.cr", "#{name} = ").should contain "#{name} : #{type}\n"
      end
      c.hover!("src/app.cr", "FILE").should start_with "```crystal\nFILE : File\n```"
    ensure
      c.try(&.cleanup)
    end
  end
end
