require "../support/feature_client"
require "../support/prelude"

# `forward_missing_to` (Phase 20 decision 10): calls that no overload of
# the wrapper fits go to the target.
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    class Engine
      def start(speed : Int32) : Bool
        true
      end

      def size : Int32
        1
      end
    end

    class Car
      def initialize(@engine : Engine)
      end

      def size(x : Int32) : String
        ""
      end

      forward_missing_to @engine
    end

    class Truck < Car
    end

    class Box(T)
      def initialize(@v : T)
      end

      getter inner : T { @v }
      forward_missing_to inner
    end

    class Loop
      forward_missing_to self.me

      def me : Loop
        self
      end
    end

    car = Car.new(Engine.new)
    a = car.start(1)
    b = car.size
    c = car.size(1)
    d = Truck.new(Engine.new).start(2)
    e = Box(Engine).new(Engine.new).size
    f = Loop.new.nope
    car.
    CR
}

describe "forward_missing_to" do
  it "resolves calls that the wrapper doesn't fit on the target" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "a = ").should contain "a : Bool\n"
      # `size` exists on Car, but no overload takes no argument.
      c.hover!("src/app.cr", "b = ").should contain "b : Int32\n"
      c.hover!("src/app.cr", "c = ").should contain "c : String\n"
      # Inherited by a subclass; a generic getter target.
      c.hover!("src/app.cr", "d = ").should contain "d : Bool\n"
      c.hover!("src/app.cr", "e = ").should contain "e : Int32\n"
      # A type that forwards to itself ends.
      c.hover!("src/app.cr", "f = ").should_not contain "f :"
      defs = c.locations("textDocument/definition", "src/app.cr", "car.start", 4)
      defs.map { |l| {l.line, l.character} }.should eq [{2, 6}] # Engine#start
    end
  end

  it "completes the target's methods after the type's own" do
    with_client(APP, PRELUDE_FILES) do |c|
      items = c.completion_items("src/app.cr", c.pos("src/app.cr", "\ncar.", 5))
      labels = items.map(&.["label"].as_s)
      labels.should contain "start"
      labels.index!("size").should be < labels.index!("start")
      items.find! { |i| i["label"] == "start" }["sortText"].as_s.should start_with "3"
    end
  end
end
