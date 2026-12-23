require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

RETURN_APP = {
  "src/r.cr" => <<-CR,
    class Item
      getter name : String
      def initialize(@name)
      end
      def label
        name + "!"
      end
      def count(xs : Array(String))
        xs.size
      end
      def raw(x)
        x
      end
      def done : Nil
      end
    end
    CR
}

NARROWED_APP = {
  "src/n.cr" => <<-CR,
    abstract class Base
    end
    class Foo < Base
    end
    class Bar < Base
    end
    def u : Int32 | String
      1
    end
    def n2 : Base?
      Foo.new
    end
    def n : Foo?
      Foo.new
    end
    def num : Int32
      1
    end
    abstract class Shape
      abstract def area : Number
    end
    class Sq < Shape
      def area : Number
        1.5
      end
    end
    class Pl
      def m : Base
        Foo.new
      end
    end
    class Pl2 < Pl
      def m : Base
        Bar.new
      end
    end
    CR
}

describe "inlay type hints" do
  it "returns inlay type hints for non-obvious locals" do
    with_client(TYPED_APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 40, character: 0}}})
      got = hints.as_a.map { |h| {h["position"]["line"].as_i, h["label"].as_s} }
      got.should contain({20, ": User"})
      got.should contain({21, ": Array(String)"})
      got.should contain({21, ": User"}) # block arg `u`
      got.should contain({22, ": Int32"})
    end
  end
end

describe "inferred return types" do
  it "shows inferred returns in hover and inlay hints" do
    with_client(RETURN_APP, PRELUDE_FILES) do |c|
      u = c.open("src/r.cr")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/r.cr", "label")})
      h["contents"]["value"].as_s.should contain("→ `String` (inferred)")
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 20, character: 0}}})
      got = hints.as_a.map { |x| {x["position"]["line"].as_i, x["label"].as_s} }
      got.should contain({4, " : String"})
      got.should contain({7, " : Int32"})
      # After the closing paren of `def count(xs : Array(String))`, and after
      # the name when there are no parens.
      chars = hints.as_a.to_h { |x| {x["position"]["line"].as_i, x["position"]["character"].as_i} }
      chars[7].should eq "  def count(xs : Array(String))".size
      chars[4].should eq "  def label".size
      got.map(&.[0]).should_not contain(10) # raw(x): unknown
      got.map(&.[0]).should_not contain(13) # declared
      got.map(&.[0]).should_not contain(2)  # initialize
    end
  end

  it "shows the narrowed body type on annotated def names" do
    with_client(NARROWED_APP, PRELUDE_FILES) do |c|
      c.open("src/n.cr")
      c.hover!("src/n.cr", "u :").should contain("→ `Int32` (inferred)")
      c.hover!("src/n.cr", "n2 :").should contain("→ `Foo` (inferred)")
      # `Foo` is a leaf: `Foo?` keeps the annotation.
      c.hover!("src/n.cr", "n :").should_not contain("(inferred)")
      # A leaf annotation cannot be narrowed.
      c.hover!("src/n.cr", "num :").should_not contain("(inferred)")
      # The abstract def shows only its annotation (first `area` name).
      c.hover!("src/n.cr", "area : Number").should_not contain("(inferred)")
      c.hover!("src/n.cr", "area : Number\n    1.5").should contain("→ `Float64` (inferred)")
      # `Pl2` overrides `Pl#m`, so `Pl#m` keeps its annotation; nothing
      # overrides `Pl2#m`.
      c.hover!("src/n.cr", "m : Base\n    Foo").should_not contain("(inferred)")
      c.hover!("src/n.cr", "m : Base\n    Bar").should contain("→ `Bar` (inferred)")
    end
  end
end

describe "inlay hints where the type is written" do
  src = <<-CR
    def q2 : Int32
      1
    end

    def run(xs : Array(Int32)) : Nil
      f = ->(x : Int32, y : String) { x }
      g = ->(x : Int32) : Int32 { x }
      xs.each { |e| e }
      u = uninitialized Int32
      v = q2.as(Int32)
      w = q2.as?(Int32)
      t = q2
      {f, g, u, v, w, t}
      nil
    end
    CR

  it "skips annotated proc params, `uninitialized T` and `.as(T)`" do
    with_client({"src/a.cr" => src}, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 20, character: 0}}})
      lines = src.lines
      got = hints.as_a.map do |h|
        l = h["position"]["line"].as_i
        ch = h["position"]["character"].as_i
        "#{lines[l][0, ch].strip}#{h["label"].as_s}"
      end
      got.should eq [
        "f: Proc(Int32, String, Int32)",
        "g: Proc(Int32, Int32)",
        "xs.each { |e: Int32",
        "w: Int32?",
        "t: Int32",
      ]
    end
  end
end

# Empty parens produce no `param_list` node, only `(` `)` tokens.
describe "return type hint after empty parens" do
  src = <<-CR
    def foo()
    end

    def self.bar( )
      1
    end

    def baz
      "s"
    end

    def qux(x : Int32)
      x
    end
    CR

  it "anchors after `)` with or without params, after the name without parens" do
    with_client({"src/a.cr" => src}, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 20, character: 0}}})
      lines = src.lines
      got = hints.as_a.select { |h| h["label"].as_s.starts_with?(" : ") }.map do |h|
        l = h["position"]["line"].as_i
        ch = h["position"]["character"].as_i
        "#{lines[l][0, ch]}#{h["label"].as_s}|#{lines[l][ch..]}"
      end
      got.should eq [
        "def foo() : Nil|",
        "def self.bar( ) : Int32|",
        "def baz : String|",
        "def qux(x : Int32) : Int32|",
      ]
    end
  end
end

private IVAR_APP = {
  "src/iv.cr" => <<-CR,
    class Foo
      property name = "my name"
      getter? ok = true
      class_property count = 0
      getter typed : String = "x"
      getter from_init
      getter unknown = some_call
      @x = 1
      @@y = 1.5
      @z : Int32 = 1
      @w = some_call

      def initialize(@from_init : Int32)
      end
    end

    record Point, x = 1, y : Int32 = 2
    CR
}

describe "ivar declaration hints" do
  it "show the type after ivars declared without one" do
    with_client(IVAR_APP, PRELUDE_FILES) do |c|
      u = c.open("src/iv.cr")
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 30, character: 0}}})
      got = hints.as_a.map { |h| {h["position"]["line"].as_i, h["position"]["character"].as_i, h["label"].as_s} }
      got.should eq [
        {1, 15, " : String"},
        {2, 12, " : Bool"},
        {3, 22, " : Int32"},
        {5, 18, " : Int32"},
        {7, 4, " : Int32"},
        {8, 5, " : Float64"},
        {16, 15, " : Int32"},
      ]
    end
  end
end

describe "capping long inlay hint labels" do
  src = <<-CR
    class VeryLongFirstComponent
    end

    class VeryLongSecondComponent
    end

    alias ShortPair = VeryLongFirstComponent | VeryLongSecondComponent

    def make_union(flag : Bool)
      flag ? VeryLongFirstComponent.new : VeryLongSecondComponent.new
    end

    def pair_as_alias(flag : Bool) : ShortPair
      flag ? VeryLongFirstComponent.new : VeryLongSecondComponent.new
    end

    class Boxed
      property items = [VeryLongFirstComponent.new, VeryLongSecondComponent.new]
    end

    def run(flag : Bool)
      u = make_union(flag)
      short = pair_as_alias(flag)
      arr = [VeryLongFirstComponent.new, VeryLongSecondComponent.new]
      arr.each { |elem| elem }
      {u, short, arr}
    end
    CR

  it "caps local, block param, return, and ivar hints while keeping full hover and maxTypeLength 0" do
    with_client({"src/cap.cr" => src}, PRELUDE_FILES) do |c|
      u = c.open("src/cap.cr")
      hints = -> {
        c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 30, character: 0}}})
          .as_a.map { |h| {h["position"]["line"].as_i + 1, h["label"].as_s} }
      }
      capped = hints.call
      capped.should contain({9, " : VeryLongSecondComponent | ..."})
      capped.should contain({18, " : Array(VeryLongSecondComponent | ...)"})
      capped.should contain({22, ": VeryLongSecondComponent | ..."})
      # Alias display applies before capping: ShortPair fits under 30 chars.
      capped.should contain({23, ": ShortPair"})
      capped.should contain({24, ": Array(VeryLongSecondComponent | ...)"})
      capped.should contain({25, ": VeryLongSecondComponent | ..."})

      # Hover always shows the full uncapped type.
      c.hover!("src/cap.cr", "u = make_union").should contain "u : VeryLongSecondComponent | VeryLongFirstComponent"

      # maxTypeLength = 0 disables capping.
      c.notify("workspace/didChangeConfiguration", {settings: {clearLs: {inlayHints: {maxTypeLength: 0}}}})
      full = hints.call
      full.should contain({9, " : VeryLongSecondComponent | VeryLongFirstComponent"})
      full.should contain({18, " : Array(VeryLongSecondComponent | VeryLongFirstComponent)"})
      full.should contain({22, ": VeryLongSecondComponent | VeryLongFirstComponent"})
      full.should contain({24, ": Array(VeryLongSecondComponent | VeryLongFirstComponent)"})
      full.should contain({25, ": VeryLongSecondComponent | VeryLongFirstComponent"})
    end
  end

  nt_src = <<-CR
    class VeryLongFirstValue
    end

    def feature_capabilities
      {
        documentSymbolProvider:  true,
        workspaceSymbolProvider: true,
        foldingRangeProvider:    true,
      }
    end

    def short_head_entry
      {name: "x", kind: 1, detail: "y"}
    end

    def maybe_capabilities(flag : Bool)
      flag ? {documentSymbolProvider: true, hoverProvider: true} : nil
    end

    def make_pair_hash
      {"k" => VeryLongFirstValue.new}
    end

    def make_pair_tuple
      {VeryLongFirstValue.new, "tail", 1}
    end

    def use_structured
      caps = feature_capabilities
      tup = make_pair_tuple
      map = make_pair_hash
      fn = ->(a : Int32, b : Int32, c : VeryLongFirstValue) { c }
      {caps, tup, map, fn}
    end
    CR

  it "caps NamedTuple, Tuple, Hash, Proc, and nilable container hints while keeping full hover" do
    with_client({"src/nt.cr" => nt_src}, PRELUDE_FILES) do |c|
      u = c.open("src/nt.cr")
      hints = -> {
        c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 40, character: 0}}})
          .as_a.map { |h| {h["position"]["line"].as_i + 1, h["label"].as_s} }
      }
      capped = hints.call
      capped.should contain({4, " : NamedTuple(...)"})
      capped.should contain({12, " : NamedTuple(name: String, ...)"})
      capped.should contain({16, " : NamedTuple(...)?"})
      capped.should contain({20, " : Hash(String, ...)"})
      capped.should contain({24, " : Tuple(VeryLongFirstValue, ...)"})
      capped.should contain({28, " : Tuple(...)"})
      capped.should contain({29, ": NamedTuple(...)"})
      capped.should contain({30, ": Tuple(VeryLongFirstValue, ...)"})
      capped.should contain({31, ": Hash(String, ...)"})
      capped.should contain({32, ": Proc(Int32, Int32, ...)"})

      c.hover!("src/nt.cr", "feature_capabilities\n")
        .should contain "NamedTuple(documentSymbolProvider: Bool, workspaceSymbolProvider: Bool, foldingRangeProvider: Bool)"

      c.notify("workspace/didChangeConfiguration", {settings: {clearLs: {inlayHints: {maxTypeLength: 0}}}})
      full = hints.call
      full.should contain({4, " : NamedTuple(documentSymbolProvider: Bool, workspaceSymbolProvider: Bool, foldingRangeProvider: Bool)"})
      full.should contain({12, " : NamedTuple(name: String, kind: Int32, detail: String)"})
      full.should contain({16, " : NamedTuple(documentSymbolProvider: Bool, hoverProvider: Bool)?"})
      full.should contain({20, " : Hash(String, VeryLongFirstValue)"})
      full.should contain({24, " : Tuple(VeryLongFirstValue, String, Int32)"})
      full.should contain({32, ": Proc(Int32, Int32, VeryLongFirstValue, VeryLongFirstValue)"})
    end
  end
end

describe "inlay hint body pre-filter" do
  src = <<-CR
    def helper : Int32
      1
    end

    def explicit_fn : Int32
      hidden = helper
      hidden
    end
    CR

  it "skips inferring bodies without hintable locals or block args in the requested range" do
    with_client({"src/filter.cr" => src}, PRELUDE_FILES) do |c|
      u = c.open("src/filter.cr")
      # Header-only range (explicit return type, no local/block_arg in range):
      # body inference must not run.
      header_only = c.request("textDocument/inlayHint", {
        textDocument: {uri: u},
        range:        {start: {line: 4, character: 0}, end: {line: 4, character: 20}},
      })
      header_only.as_a.should be_empty

      stats_before = c.request("clearLs/memoryStats")
      results_before = stats_before["typings"]["entries"].as_a.sum(&.["results_total"].as_i)
      results_before.should eq 0

      # Expanding the range to include `hidden` infers the body and emits the hint.
      full = c.request("textDocument/inlayHint", {
        textDocument: {uri: u},
        range:        {start: {line: 4, character: 0}, end: {line: 7, character: 0}},
      })
      got = full.as_a.map { |h| {h["position"]["line"].as_i, h["label"].as_s} }
      got.should eq [{5, ": Int32"}]

      stats_after = c.request("clearLs/memoryStats")
      results_after = stats_after["typings"]["entries"].as_a.sum(&.["results_total"].as_i)
      results_after.should eq 1
    end
  end
end

describe "shortening inlay hint namespaces" do
  src = <<-CR
    module Parent
      struct Node
        property field = "default"
      end

      module Other
        struct Item
        end
      end

      module Child
        def self.node
          Node.new
        end

        def self.other_item
          Other::Item.new
        end

        def self.nodes
          [Node.new]
        end

        def self.consume
          x = node
          y = other_item
          xs = nodes
          xs.each { |n| n }
          {x, y, xs}
          return
        end
      end

      module Shadowed
        struct Node
        end

        def self.outer : Parent::Node
          Parent::Node.new
        end

        def self.use
          z = outer
          z
        end
      end
    end
    CR

  it "strips shared lexical prefixes by default and keeps full qualification when inlayHints.shortenTypes is disabled" do
    with_client({"src/ns.cr" => src}, PRELUDE_FILES) do |c|
      u = c.open("src/ns.cr")
      hints = -> {
        c.request("textDocument/inlayHint", {
          textDocument: {uri: u},
          range:        {start: {line: 0, character: 0}, end: {line: 50, character: 0}},
        }).as_a.map { |h| {h["position"]["line"].as_i + 1, h["label"].as_s} }
      }

      # Enabled by default: strips shared lexical prefixes.
      short = hints.call
      short.should contain({12, " : Node"})
      short.should contain({16, " : Other::Item"})
      short.should contain({20, " : Array(Node)"})
      short.should contain({25, ": Node"})
      short.should contain({26, ": Other::Item"})
      short.should contain({27, ": Array(Node)"})
      short.should contain({28, ": Node"})
      # Shadowed `Parent::Node` stays qualified inside `Parent::Shadowed`.
      short.should contain({43, ": Parent::Node"})

      # Hover still shows full qualification.
      c.hover!("src/ns.cr", "x = node").should contain("x : Parent::Node")
      c.hover!("src/ns.cr", "self.node", 5).should contain("→ `Parent::Node` (inferred)")

      # Disable inlayHints.shortenTypes dynamically.
      c.notify("workspace/didChangeConfiguration", {settings: {clearLs: {inlayHints: {shortenTypes: false}}}})
      full = hints.call
      full.should contain({12, " : Parent::Node"})
      full.should contain({16, " : Parent::Other::Item"})
      full.should contain({20, " : Array(Parent::Node)"})
      full.should contain({25, ": Parent::Node"})
      full.should contain({26, ": Parent::Other::Item"})
      full.should contain({27, ": Array(Parent::Node)"})
      full.should contain({28, ": Parent::Node"})
      full.should contain({43, ": Parent::Node"})
    end
  end
end

describe "inlay hints for defaulted parameters" do
  # Regression coverage for #52.
  it "shows inferred types for standalone chained defaults and omitted call-site defaults" do
    src = <<-CR
      struct Options
        property size : Int32 = 1
      end

      def make_options
        Options.new
      end

      def chained_defaults(a = 1, b = a + 1, opts = make_options)
        x = a
        y = b
        z = opts
        {x, y, z}
      end

      def call_omitted_default
        r = chained_defaults
        r
      end
      CR
    with_client({"src/defaults.cr" => src}, PRELUDE_FILES) do |c|
      u = c.open("src/defaults.cr")
      hints = c.request("textDocument/inlayHint", {
        textDocument: {uri: u},
        range:        {start: {line: 0, character: 0}, end: {line: 25, character: 0}},
      }).as_a.map { |h| {h["position"]["line"].as_i + 1, h["label"].as_s} }
      hints.should contain({9, " : Tuple(Int32, Int32, Options)"})
      hints.should contain({10, ": Int32"})
      hints.should contain({11, ": Int32"})
      hints.should contain({12, ": Options"})
      hints.should contain({16, " : Tuple(Int32, Int32, Options)"})
      hints.should contain({17, ": Tuple(Int32, Int32, Options)"})
    end
  end
end
