require "../support/feature_client"
require "../support/prelude"

# Constructors (roadmap Phase 23): what `new` returns, against the
# compiler's `typeof` (Crystal 1.22).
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

describe "constructors" do
  it "type a hand-written self.new by its body" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      {"b" => "String", "e" => "String", "w1" => "W", "w2" => "W", "r" => "NoReturn", "hw" => "W"}.each do |name, type|
        c.hover!("src/app.cr", "#{name} = ").should contain "#{name} : #{type}\n"
      end
      c.hover!("src/app.cr", "B_CONST").should start_with "```crystal\nB_CONST : String\n```"
      c.hover!("src/app.cr", "W_CONST").should start_with "```crystal\nW_CONST : W\n```"
      # Gap: an ivar's initializer is typed without inferring calls; a
      # custom `self.new` leaves it unknown (the compiler: String).
      c.hover!("src/app.cr", "he = ").should_not contain "he : E"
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
