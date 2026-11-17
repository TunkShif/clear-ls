require "../support/feature_client"

# Phase 22 step 2: owner type params of a class method called on a bare
# generic are bound from the arguments and the block's value. Each row
# is the compiler's type (`typeof`, Crystal 1.22), or a listed gap.
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    class MyBox(T)
      def initialize(@v : T)
      end

      def self.wrap(v : T)
        new(v)
      end
    end

    a1 = Array.new(3) { "x" }
    a2 = Deque.new(3) { 1 }
    a3 = Pointer.malloc(3) { 1.5 }
    b1 = Set.new([1])
    b2 = Deque.new([1])
    b3 = Slice.new(3, 1)
    b4 = Pointer.malloc(3, 1)
    b5 = Iterator.of(1)
    b6 = Hash.zip([1], ["a"])
    b7 = MyBox.wrap(1)
    c1 = Range.new(1, 2, exclusive: true)
    k1 = Array(String).new(3) { "x" }
    k2 = MyBox.new(1)
    g1 = Iterator.of { 1 }
    g2 = Slice.new(3) { 1.5 }
    u1 = Slice.new(unknown_thing, 3)
    u2 = Pointer.malloc(unknown_thing, 1)
    nil
    CR
}

describe "class methods of a bare generic" do
  it "bind the owner's type params like the compiler", tags: "slow" do
    c = FeatureClient.new(APP, real_stdlib: true)
    begin
      c.open("src/app.cr")
      {"a1" => "Array(String)", "a2" => "Deque(Int32)", "a3" => "Pointer(Float64)",
       "b1" => "Set(Int32)", "b2" => "Deque(Int32)", "b3" => "Slice(Int32)", "b4" => "Pointer(Int32)",
       "b5" => "Iterator::SingletonIterator(Int32)", "b6" => "Hash(Int32, String)", "b7" => "MyBox(Int32)",
       "c1" => "Range(Int32, Int32)", "k1" => "Array(String)", "k2" => "MyBox(Int32)",
       # Gaps (the type comes from the body's summary; the compiler:
       # `SingletonProcIterator(Int32)`, `Slice(Float64)`).
       "g1" => "Iterator::SingletonProcIterator(?)", "g2" => "Slice",
       # An argument with no type: other overloads may fit
       # (`new(size, value : T)` would bind T to Int32).
       "u1" => "Slice", "u2" => "Pointer(?)"}.each do |name, type|
        c.hover!("src/app.cr", "#{name} = ").should contain "#{name} : #{type}\n"
      end
    ensure
      c.try(&.cleanup)
    end
  end
end
