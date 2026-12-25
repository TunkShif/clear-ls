require "../support/feature_client"
require "../support/prelude"

# Whitebox static-engine tests (compiler worker OFF) for advanced Crystal type
# idioms: previous_def reopening, recursive aliases + exhaustive case/in,
# phantom unit generics + metatype (T.class) overloads, algebraic Outcome(T, E),
# and C lib unions + extern structs.
# Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).

private def idioms_app(src : String, name : String = "idioms") : Hash(String, String)
  {
    "shard.yml"  => "name: #{name}\ntargets:\n  #{name}:\n    main: src/app.cr\n",
    "src/app.cr" => src,
  }
end

describe "advanced Crystal type idioms (pure static engine)" do
  it "infers reopened methods using previous_def and preserves getters from both blocks" do
    src = <<-CR
      class Queue
        @count = 0

        def push(item : String) : self
          @count = @count + 1
          self
        end
      end

      class Queue
        getter total : Int32 = 0

        def push(item : String) : self
          @total = @total + 1
          previous_def(item)
        end
      end

      def use_queue
        q = Queue.new.push("a")
        t = q.total
        {q, t}
      end
      CR
    with_client(idioms_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      c.open("src/app.cr")
      c.hover!("src/app.cr", "q = Queue.new").should contain("q : Queue")
      c.hover!("src/app.cr", "t = q.total").should contain("t : Int32")
    end
  end

  it "handles recursive type aliases and exhaustive case ... in narrowing" do
    src = <<-CR
      alias Expr = Int32 | Tuple(Symbol, Array(Expr))

      def eval_expr(node : Expr) : Int32
        case node
        in Int32
          num = node
          num
        in Tuple(Symbol, Array(Expr))
          pair = node
          0
        end
      end

      def use_expr(e : Expr)
        res = eval_expr(e)
        res
      end
      CR
    with_client(idioms_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      c.open("src/app.cr")
      c.hover!("src/app.cr", "num = node").should contain("num : Int32")
      c.hover!("src/app.cr", "pair = node").should contain("Tuple(Symbol, Array(Expr))")
      c.hover!("src/app.cr", "res = eval_expr").should contain("res : Int32")
    end
  end

  it "infers phantom unit generic structs and metatype (T.class) overloads" do
    src = <<-CR
      module Dim
        struct Meters; end
        struct Seconds; end
        struct Rate; end
      end

      struct Measure(U)
        getter raw : Float64

        def initialize(@raw : Float64)
        end

        def +(other : Measure(U)) : Measure(U)
          Measure(U).new(@raw + other.raw)
        end
      end

      def rate_of(dist : Measure(Dim::Meters), span : Measure(Dim::Seconds)) : Measure(Dim::Rate)
        Measure(Dim::Rate).new(dist.raw)
      end

      def default_zero(kind : Int32.class) : Int32
        0
      end

      def default_zero(kind : String.class) : String
        ""
      end

      def use_phantom
        d = Measure(Dim::Meters).new(10.0) + Measure(Dim::Meters).new(5.0)
        r = rate_of(d, Measure(Dim::Seconds).new(3.0))
        zi = default_zero(Int32)
        zs = default_zero(String)
        {d, r, zi, zs}
      end
      CR
    with_client(idioms_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      c.open("src/app.cr")
      c.hover!("src/app.cr", "d = Measure").should contain("d : Measure(Dim::Meters)")
      c.hover!("src/app.cr", "r = rate_of").should contain("r : Measure(Dim::Rate)")
      c.hover!("src/app.cr", "zi = default_zero").should contain("zi : Int32")
      c.hover!("src/app.cr", "zs = default_zero").should contain("zs : String")
    end
  end

  it "infers generic Outcome(T, E)#map with forall U block return type" do
    src = <<-CR
      struct Outcome(T, E)
        def self.ok(val : T) : self
          new
        end

        def map(& : T -> U) : Outcome(U, E) forall U
          Outcome(U, E).new
        end

        def unwrap_or(fallback : T) : T
          fallback
        end
      end

      def use_outcome
        raw = Outcome(Int32, String).ok(42)
        mapped = raw.map { |n| "ok" }
        val = mapped.unwrap_or("err")
        {mapped, val}
      end
      CR
    with_client(idioms_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      c.open("src/app.cr")
      c.hover!("src/app.cr", "mapped = raw.map").should contain("mapped : Outcome(String, String)")
      c.hover!("src/app.cr", "val = mapped.unwrap_or").should contain("val : String")
    end
  end

  it "resolves C lib union fields, @[Extern] structs, and fun signatures" do
    src = <<-CR
      lib LibDemo
        union FloatBits
          flt : Float32
          raw : UInt64
        end

        @[Extern]
        struct Pair
          key : Int32
          weight : Float64
        end

        fun hypot(x : Float64, y : Float64) : Float64
      end

      def use_c
        bits = LibDemo::FloatBits.new
        u = bits.raw
        pair = LibDemo::Pair.new
        w = pair.weight
        h = LibDemo.hypot(3.0, 4.0)
        {u, w, h}
      end
      CR
    with_client(idioms_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      c.open("src/app.cr")
      c.hover!("src/app.cr", "u = bits.raw").should contain("u : UInt64")
      c.hover!("src/app.cr", "w = pair.weight").should contain("w : Float64")
      c.hover!("src/app.cr", "h = LibDemo.hypot").should contain("h : Float64")
    end
  end
end
