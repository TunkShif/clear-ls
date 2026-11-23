require "../support/feature_client"
require "../support/prelude"

# A call on an abstract class dispatches to every concrete descendant that
# defines the method (issue #17, step 1).
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    abstract class Base
    end

    class Foo < Base
      def each(& : Int32 ->) : Int32
      end
    end

    class Bar < Base
      def each(& : String ->) : String
      end
    end

    class Mid < Base
      def each(& : Char ->) : Char
      end
    end

    abstract class Shape
      abstract def area(& : Float64 ->) : Float64
    end

    class Sq < Shape
      def area(& : Float64 ->) : Float64
        1.0
      end
    end

    class Ci < Shape
      def area(& : Float64 ->) : Float64
        2.0
      end
    end

    abstract class EBase
      abstract def each(&)
    end

    class E1 < EBase
      def each
        yield 1
      end
    end

    class E2 < EBase
      def each
        yield "s"
      end
    end

    abstract class Wide
    end

    class W1 < Wide
      def go(& : Int32 ->) : Nil
      end
    end
    class W2 < Wide
      def go(& : Int32 ->) : Nil
      end
    end
    class W3 < Wide
      def go(& : Int32 ->) : Nil
      end
    end
    class W4 < Wide
      def go(& : Int32 ->) : Nil
      end
    end
    class W5 < Wide
      def go(& : Int32 ->) : Nil
      end
    end
    class W6 < Wide
      def go(& : Int32 ->) : Nil
      end
    end
    class W7 < Wide
      def go(& : Int32 ->) : Nil
      end
    end
    class W8 < Wide
      def go(& : Int32 ->) : Nil
      end
    end
    class W9 < Wide
      def go(& : Int32 ->) : Nil
      end
    end

    class Plain
      def go(& : Int32 ->) : Nil
      end
    end

    class P1 < Plain
      def go(& : Char ->) : Nil
      end
    end

    abstract class GBase
    end

    class G1 < GBase
      def each(& : Int32 ->) : Nil
      end
    end

    class GG(T) < GBase
      def each(& : T ->) : Nil
      end
    end

    def ab : Base
      c ? Foo.new : Bar.new
    end

    def c : Bool
      true
    end

    def sh : Shape
      c ? Sq.new : Ci.new
    end

    def eb : EBase
      c ? E1.new : E2.new
    end

    def wd : Wide
      c ? W1.new : W2.new
    end

    def gb : GBase
      c ? G1.new : GG(Int32).new
    end

    s = ab
    r = s.each { |x| x }
    m = c ? Foo.new : Bar.new
    m2 = m.each { |y| y }
    shp = sh
    ar = shp.area { |f| f }
    e = eb
    e2 = e.each { |y| y }
    w = wd
    w.go { |z| z }
    Plain.new.go { |p| p }
    g = gb
    g.each { |q| q }
    CR
}

describe "calls on an abstract receiver" do
  it "dispatches to every concrete descendant" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      x = c.hover!("src/app.cr", "x }")
      x.should contain "Char"
      x.should contain "Int32"
      x.should contain "String"
      r = c.hover!("src/app.cr", "r = ")
      r.should contain "Char"
      r.should contain "Int32"
      r.should contain "String"
      # The merged receiver still dispatches to every concrete descendant.
      c.hover!("src/app.cr", "m = ").should contain "m : Base\n"
      y = c.hover!("src/app.cr", "y }")
      y.should contain "Char"
      y.should contain "Int32"
      y.should contain "String"
      m2 = c.hover!("src/app.cr", "m2 = ")
      m2.should contain "Char"
      m2.should contain "Int32"
      m2.should contain "String"
    end
  end

  it "lists every implementation in definition" do
    with_client(APP, PRELUDE_FILES) do |c|
      defs = c.locations("textDocument/definition", "src/app.cr", "s.each", 2)
      defs.size.should eq 3
      defs.map(&.line).sort.should eq [5, 10, 15]
    end
  end

  it "keeps the declared types of an abstract def on the parent" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "f }").should contain "f : Float64\n"
      c.hover!("src/app.cr", "ar = ").should contain "ar : Float64\n"
    end
  end

  it "joins the implementations' block args when the abstract def has no restriction" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      y = c.hover!("src/app.cr", "y }")
      y.should contain "Int32"
      y.should contain "String"
    end
  end

  it "stays untyped past MAX_VIRTUAL targets" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "z }").should_not contain "z : Int32"
    end
  end

  it "does not consult subclass overrides of a concrete receiver" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "p }").should contain "p : Int32\n"
    end
  end

  it "does not crash on a generic descendant" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "q }").should_not be_nil
    end
  end
end
