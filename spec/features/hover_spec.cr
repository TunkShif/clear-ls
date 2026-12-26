require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

# A file whose first item is a def: the file body and that def's body
# start at the same byte, and inference results keyed by body start used
# to cross (wrong types, `Index out of bounds` on hover).
LEADING_DEF = <<-CR
  def add(a, b)
    a + b
  end

  foo = add 1, 2
  bar = add "foo", "bar"
  CR

private def check_leading_def(prefix : String, def_first : Bool)
  # A loose file (no shard.yml) and the same text as a project's target.
  [{"loose/foo.cr", {"loose/foo.cr" => prefix + LEADING_DEF}},
   {"src/app.cr", {"shard.yml"  => "name: app\nversion: 0.1.0\ntargets:\n  app:\n    main: src/app.cr\n",
                   "src/app.cr" => prefix + LEADING_DEF}}].each do |path, files|
    c = FeatureClient.new(files, PRELUDE_FILES)
    begin
      u = c.open(path)
      c.hover(path, "a + b").not_nil!.should contain("a") if def_first
      c.hover(path, "foo =").not_nil!.should contain("foo : Int32")
      c.hover(path, "bar =").not_nil!.should contain("bar : String")
      c.hover(path, "add 1").not_nil!.should contain("→ `Int32`")
      c.hover(path, "add \"foo\"").not_nil!.should contain("→ `String`")
      c.hover(path, "a + b").not_nil!.should contain("a") unless def_first
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 20, character: 0}}})
      got = hints.as_a.map(&.["label"].as_s)
      got.should contain(": Int32")
      got.should contain(": String")
      refs = c.request("textDocument/references", {textDocument: {uri: u}, position: c.pos(path, "add 1"), context: {includeDeclaration: true}})
      refs.as_a.size.should eq 3
      # Semantic tokens include the file body's locals (`foo` at col 0).
      data = c.request("textDocument/semanticTokens/full", {textDocument: {uri: u}})["data"].as_a.map(&.as_i)
      line = col = 0
      starts = [] of {Int32, Int32}
      data.each_slice(5) do |(dl, dc, _, _, _)|
        col = dl == 0 ? col + dc : dc
        line += dl
        starts << {line, col}
      end
      starts.should contain({c.pos(path, "foo =")[:line], 0})
    ensure
      c.cleanup
    end
  end
end

HOVER_GAPS_APP = {
  "src/g.cr" => <<-CR,
    enum Color
      Red
    end

    module Shape
      abstract def area(scale : Int32) : Int32
    end

    struct Point
      property x : Int32 = 0
    end

    def run(t : {Int32, String}, c : Color)
      first, second = t
      pr = ->(v : Int32) { v + 1 }
      w = pr.call(1)
      q = c.red?
      b = 1_u8
      nt = {name: "n"}
      i = 0
      i += 1
    end
    CR
}

private PSEUDO_STD = C_STD.merge({
  "docs_pseudo_methods.cr" => <<-CR,
    {% skip_file unless flag?(:docs) %}

    # Returns the size of the given type as number of bytes.
    def __crystal_pseudo_sizeof(type : Class) : Int32
    end

    # Returns a `Pointer` to the contents of a variable.
    def __crystal_pseudo_pointerof(variable : T) : Pointer(T) forall T
    end

    class Object
      # Returns `true` if `self` inherits or includes *type*.
      def __crystal_pseudo_is_a?(type : Class) : Bool
      end
    end

    # Similar in usage to `Nil`. `Void` is preferred for C lib bindings.
    struct CRYSTAL_PSEUDO__Void
    end

    # Some expressions won't return to the current scope.
    struct CRYSTAL_PSEUDO__NoReturn
    end
    CR
})

private PSEUDO_APP = {
  "src/app.cr" => <<-CR,
    lib LibV
      fun take(p : Void*) : Void
    end

    def stop : NoReturn
      raise "x"
    end

    def nothing : Void
    end

    def run(x : Int32)
      size = sizeof(Int32)
      ptr = pointerof(x)
      raw = uninitialized Void*
      ok = x.is_a?(Int32)
      n = nothing
      LibV.take(raw)
    end
    CR
}

# A type first opened without a doc (stdlib `File`: `class File <
# IO::FileDescriptor; end` before the requires, documented below) hovers
# with the first reopening's doc, like the compiler's `type.doc ||= ...`.
TYPE_DOC_SRC = <<-CR
  class Base
  end

  class Thing < Base
  end

  # The documented reopening.
  class Thing < Base
    def x; end
  end

  # Second doc, not shown.
  class Thing
  end

  # Documented first.
  class Other
  end

  # Later doc, not shown.
  class Other
  end

  class Bare
  end

  class Bare
  end

  t = Thing
  o = Other
  b = Bare
  CR

describe "type hover" do
  it "hovers types with signature and doc" do
    with_client(APP) do |c|
      u = c.open("src/app.cr")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "User)")})
      h["contents"]["value"].as_s.should eq "```crystal\nclass App::Models::User\n```\n\nA user account."
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "Base")})
      h["contents"]["value"].as_s.should contain("abstract class Dep::Base")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "VERSION")})
      h["contents"]["value"].as_s.should contain(%(App::VERSION = "1.0"))
    end
  end
end

describe "hover on locals" do
  it "hovers locals with inferred types" do
    with_client(TYPED_APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "first = ")})
      h["contents"]["value"].as_s.should start_with("```crystal\nfirst : App::User\n```")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "names = ")})
      h["contents"]["value"].as_s.should contain("names : Array(String)")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "u.name")})
      h["contents"]["value"].as_s.should contain("u : App::User")
    end
  end

  it "hovers declared locals with their flow type and the declaration" do
    app = {"src/d.cr" => "def m\n  n : Int32 | String = 1\n  n\nend\n"}
    with_client(app, PRELUDE_FILES) do |c|
      u = c.open("src/d.cr")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/d.cr", "  n\n", 2)})
      v = h["contents"]["value"].as_s
      v.should start_with("```crystal\nn : Int32\n```")
      v.should contain("(declared `Int32 | String`)")
    end
  end
end

describe "flow-sensitive hover" do
  it "hovers the type at the reference's program point" do
    with_client(FLOW_APP, PRELUDE_FILES) do |c|
      c.hover!("src/flow.cr", "x.size", open: true).should start_with("```crystal\nx : String\n```")
      c.hover!("src/flow.cr", "x = 1", open: true).should contain("x : Int32")
      c.hover!("src/flow.cr", "line.size\n  end", open: true).should contain("line : String\n")
      c.hover!("src/flow.cr", "line.size\n  y", open: true).should contain("line : String?")
      c.hover!("src/flow.cr", "y.abs", open: true).should contain("y : Int32\n")
      c.hover!("src/flow.cr", "y.upcase", open: true).should contain("y : String\n")
    end
  end
end

describe "hover on overloaded calls" do
  it "hovers the viable overloads of a call" do
    with_client(CALLS_APP, PRELUDE_FILES) do |c|
      h = c.hover!("src/calls.cr", "gets(10)", open: true)
      h.should contain("def IO#gets(limit : Int, chomp : Bool = false)")
      h.should_not contain("delimiter")
      h = c.hover!("src/calls.cr", "gets(value)", open: true)
      h.scan("def IO#gets").size.should eq 4
      h = c.hover!("src/calls.cr", "gets(\"END\"", open: true)
      h.should contain("def IO#gets(delimiter : String, chomp = false)")
      h.scan("def IO#gets").size.should eq 1
    end
  end
end

describe "declaration hover" do
  it "does not print an ivar's initializer value as its type" do
    with_client({"src/app.cr" => <<-CR}, PRELUDE_FILES) do |c|
      class Widget
      end

      def make_widget
        Widget.new
      end

      class Panel
        @widget = make_widget
        @unknown = missing_call
        getter items = [1, 2]
        getter bad = missing_call
        @count : Int32 = 0
        @missing : Missing

        def show
          {@widget, @unknown, @items, @bad, @count, @missing}
        end
      end

      record Rec, val = make_widget, bad = missing_call

      struct Rec
        def get
          {@val, @bad}
        end
      end
      CR
      c.open("src/app.cr")
      # Resolved initializers show their inferred type at uses and declarations.
      c.hover!("src/app.cr", "{@widget", 1).should eq "```crystal\n@widget : Widget\n```\n\ninstance variable of `Panel`"
      c.hover!("src/app.cr", "@items,").should eq "```crystal\n@items : Array(Int32)\n```\n\ninstance variable of `Panel`"
      c.hover!("src/app.cr", "@widget =").should contain "@widget : Widget"
      # Unknown initializers stay bare and never print the value expression as a type.
      c.hover!("src/app.cr", "@unknown,").should eq "```crystal\n@unknown\n```\n\ninstance variable of `Panel`"
      c.hover!("src/app.cr", "@bad,").should eq "```crystal\n@bad\n```\n\ninstance variable of `Panel`"
      # A written type keeps its detail, even one that does not resolve.
      c.hover!("src/app.cr", "@count,").should contain "@count : Int32"
      c.hover!("src/app.cr", "@missing}").should contain "@missing : Missing"
      # A record default's detail is the value text, never shown as a type.
      c.hover!("src/app.cr", "@val").should_not contain "make_widget"
      c.hover!("src/app.cr", "@bad}").should eq "```crystal\n@bad\n```\n\ninstance variable of `Rec`"
    end
  end

  it "hovers ivars, cvars, and def headers" do
    with_client(FEEDBACK_APP, PRELUDE_FILES) do |c|
      c.hover("src/fb.cr", "@count\n", open: true).not_nil!.should contain("@count : Int32")
      c.hover("src/fb.cr", "@count : Int32", open: true).not_nil!.should contain("instance variable of `Counter`")
      c.hover("src/fb.cr", "@label : String)", open: true).not_nil!.should contain("@label : String")
      c.hover("src/fb.cr", "@@instances\n    new", open: true).not_nil!.should contain("class variable")
      h = c.hover("src/fb.cr", "build", open: true).not_nil!
      h.should contain("def Counter.build(label : String) : Counter")
      h.should contain("Builds a counter.")
      c.hover("src/fb.cr", "self.build", open: true).not_nil!.should contain("`self` is `Counter.class`")
      c.hover("src/fb.cr", "bump : Int32", open: true).not_nil!.should contain("def Counter#bump() : Int32")
      c.hover("src/fb.cr", "self.label", open: true).not_nil!.should contain("self : Counter\n")
      c.hover("src/fb.cr", "self.build(\"x", open: true).not_nil!.should contain("self : Counter.class")
      c.hover("src/fb.cr", "self.make\n", open: true).not_nil!.should contain("self : Counter.class")
    end
  end
end

describe "hover coverage gaps" do
  it "hovers inferred but previously unhandled positions" do
    with_client(HOVER_GAPS_APP, PRELUDE_FILES) do |c|
      c.hover("src/g.cr", "first,", open: true).not_nil!.should contain("first : Int32")
      c.hover("src/g.cr", "second =", open: true).not_nil!.should contain("second : String")
      c.hover("src/g.cr", "call(1)", open: true).not_nil!.should contain("call : Int32")
      c.hover("src/g.cr", "w =", open: true).not_nil!.should contain("w : Int32")
      c.hover("src/g.cr", "red?", open: true).not_nil!.should contain("red?() : Bool")
      c.hover("src/g.cr", "q =", open: true).not_nil!.should contain("q : Bool")
      c.hover("src/g.cr", "1_u8", open: true).not_nil!.should contain("UInt8")
      c.hover("src/g.cr", "name:", open: true).not_nil!.should contain("name : String")
      c.hover("src/g.cr", "+= 1", open: true).not_nil!.should contain("+= : Int32")
      c.hover("src/g.cr", "scale :", open: true).not_nil!.should contain("scale : Int32")
      c.hover("src/g.cr", "property", open: true).not_nil!.should contain("def Point#x() : Int32")
      c.hover("src/g.cr", "property", open: true).not_nil!.should contain("def Point#x=(x : Int32)")
    end
  end
end

describe "hover on a reopened type" do
  it "takes the doc from the first declaration that has one" do
    c = FeatureClient.new({"src/app.cr" => TYPE_DOC_SRC})
    begin
      c.open("src/app.cr")
      md = c.hover!("src/app.cr", "= Thing", 2)
      md.should start_with("```crystal\nclass Thing < Base\n```")
      md.should contain("The documented reopening.")
      md.should_not contain("Second doc")
      md.should contain("_3 declarations_")

      md = c.hover!("src/app.cr", "= Other", 2)
      md.should contain("Documented first.")
      md.should_not contain("Later doc")

      md = c.hover!("src/app.cr", "= Bare", 2)
      md.should eq "```crystal\nclass Bare\n```\n\n_2 declarations_"
    ensure
      c.cleanup
    end
  end
end

describe "file starting with a def" do
  it "keeps the file body's and the def's inference apart (def hovered first)" do
    check_leading_def("", def_first: true)
  end

  it "keeps them apart when the file body is inferred first" do
    check_leading_def("", def_first: false)
  end

  it "keeps them apart after leading blank lines" do
    check_leading_def("\n\n", def_first: true)
  end
end

describe "compiler pseudo-methods and types" do
  it "hovers pseudo-method keywords and Object pseudo-methods from docs_pseudo_methods.cr" do
    with_client(PSEUDO_APP, PSEUDO_STD) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "sizeof").not_nil!.should eq "```crystal\nsizeof(type : Class) : Int32\n```\n\nbuilt into the compiler\n\nReturns the size of the given type as number of bytes."
      c.hover("src/app.cr", "pointerof").not_nil!.should start_with("```crystal\npointerof(variable : T) : Pointer(T) forall T\n```")
      c.hover("src/app.cr", "is_a?").not_nil!.should eq "```crystal\ndef Object#is_a?(type : Class) : Bool\n```\n\nbuilt into the compiler\n\nReturns `true` if `self` inherits or includes *type*.\n\n→ `Bool`"
    end
  end

  it "hovers Void and NoReturn" do
    with_client(PSEUDO_APP, PSEUDO_STD) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "Void*").not_nil!.should eq "```crystal\nstruct Void\n```\n\nbuilt into the compiler\n\nSimilar in usage to `Nil`. `Void` is preferred for C lib bindings."
      c.hover("src/app.cr", "NoReturn").not_nil!.should start_with("```crystal\nstruct NoReturn\n```")
    end
  end

  it "prints Pointer(Void) and types a `: Void` call as Nil" do
    with_client(PSEUDO_APP, PSEUDO_STD) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "raw =").not_nil!.should start_with("```crystal\nraw : Pointer(Void)\n```")
      c.hover("src/app.cr", "n = ").not_nil!.should start_with("```crystal\nn : Nil\n```")
    end
  end

  it "keeps a user's own Void" do
    files = {"src/app.cr" => "struct Void\nend\n\nx = Pointer(Void).null\n"}
    with_client(files, PSEUDO_STD) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "Void)").not_nil!.should eq "```crystal\nstruct Void\n```"
    end
  end
end

describe "def in a macro block" do
  # `File.write`-like: no return type, a nested `{% if %}` in the params.
  lib_cr = <<-CR
    class Foo
      {% begin %}
        def self.ok(a : Int32, {% if compare_versions(Crystal::VERSION, "1.5.0") >= 0 %} @[Deprecated] {% end %} b = nil)
          a + 1
        end
      {% end %}
    end
    CR
  app = {"src/lib.cr" => lib_cr, "src/app.cr" => "require \"./lib\"\nx = Foo.ok(1)\nx\n"}

  it "infers the call's return type with the def's file closed" do
    with_client(app, PRELUDE_FILES) do |c|
      c.hover!("src/app.cr", "x\n", open: true).should start_with("```crystal\nx : Int32\n```")
    end
  end

  it "infers the call's return type with the def's file open" do
    with_client(app, PRELUDE_FILES) do |c|
      c.open("src/lib.cr")
      c.hover!("src/app.cr", "x\n", open: true).should start_with("```crystal\nx : Int32\n```")
    end
  end

  # `spawn`-like: the body is one `{% if %}`; leaving it out too would
  # make the body empty, so `Nil`.
  macro_body = <<-CR
    class Foo
      {% begin %}
        def self.ok(a : Int32, {% if compare_versions(Crystal::VERSION, "1.5.0") >= 0 %} @[Deprecated] {% end %} b = nil)
          {% if flag?(:x) %}
            a + 1
          {% else %}
            a
          {% end %}
        end
      {% end %}
    end
    CR

  it "does not type the call as Nil when the body is a macro block" do
    with_client({"src/lib.cr" => macro_body, "src/app.cr" => app["src/app.cr"]}, PRELUDE_FILES) do |c|
      c.hover!("src/app.cr", "x\n", open: true).should_not contain("Nil")
    end
  end
end

private MACRO_APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    class Object
      # Defines getters and setters.
      macro property(*names, &block)
      end

      macro forward_missing_to(delegate)
      end
    end

    module Hook
      macro included
        def hooked(x)
          x
        end
      end
    end

    # Makes greet.
    macro make_greet
      def greet
        "hi"
      end
    end

    class Inner
    end

    class Foo
      include Hook
      property name = "my name"
      getter? ok = true
      getter! maybe : Int32
      class_property count = 0
      getter from_init
      make_greet
      forward_missing_to @inner

      def initialize(@from_init : Int32)
        @inner = Inner.new
      end
    end

    foo = Foo.new(1)
    n = foo.name
    CR
}

describe "macro hover" do
  it "shows the macro on its name, like a call" do
    with_client(MACRO_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "property name").should eq "```crystal\nmacro Object#property(*names, &block)\n```\n\nDefines getters and setters."
      c.hover!("src/app.cr", "forward_missing_to @").should start_with "```crystal\nmacro Object#forward_missing_to(delegate)\n```"
      c.hover!("src/app.cr", "  make_greet", 2).should eq "```crystal\nmacro make_greet()\n```\n\nMakes greet."
      c.hover!("src/app.cr", "Hook\n  property", 1).should start_with "```crystal\nmodule Hook\n```"
      # Not defined in the fake prelude: the generated defs.
      c.hover!("src/app.cr", "getter? ok").should contain "def Foo#ok?() : Bool\n"
    end
  end

  it "shows the typed generated defs on the declared name" do
    with_client(MACRO_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "name =").should eq "```crystal\ndef Foo#name() : String\ndef Foo#name=(name : String)\n```\n\ngenerated by `property`"
      c.hover!("src/app.cr", "ok =").should eq "```crystal\ndef Foo#ok?() : Bool\n```\n\ngenerated by `getter?`"
      c.hover!("src/app.cr", "maybe :").should eq "```crystal\ndef Foo#maybe() : Int32\ndef Foo#maybe?() : Int32?\n```\n\ngenerated by `getter!`"
      c.hover!("src/app.cr", "count =").should eq "```crystal\ndef Foo.count() : Int32\ndef Foo.count=(count : Int32)\n```\n\ngenerated by `class_property`"
      c.hover!("src/app.cr", "from_init\n").should eq "```crystal\ndef Foo#from_init() : Int32\n```\n\ngenerated by `getter`"
    end
  end

  it "shows macros of the enclosing type, its superclass, and its includes" do
    with_client(MACRO_CALL_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "namespace :dian").should eq "```crystal\nmacro Base#namespace(ns)\n```\n\nSets a namespace."
      c.hover!("src/app.cr", "mixed_in :m").should eq "```crystal\nmacro Mixin#mixed_in(x)\n```"
      c.hover!("src/app.cr", "own :o").should eq "```crystal\nmacro Settings#own(x)\n```"
      c.hover!("src/app.cr", "Base.namespace", 5).should start_with "```crystal\nmacro Base#namespace(ns)\n```"
    end
  end

  it "shows the nearer one when a def and a macro share a name" do
    with_client(MACRO_DEF_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      # A subclass def hides the superclass's macro.
      c.hover!("src/app.cr", "foo 1").should start_with "```crystal\ndef "
      # A subclass macro hides the superclass's def.
      c.hover!("src/app.cr", "foo 2").should start_with "```crystal\nmacro "
      # Same level: the macro wins.
      c.hover!("src/app.cr", "bar 3").should start_with "```crystal\nmacro "
      # An extended module's def does not hide a macro.
      c.hover!("src/app.cr", "foo 4").should start_with "```crystal\nmacro "
      # The same from an explicit type receiver.
      c.hover!("src/app.cr", "SubA.foo 5", 5).should start_with "```crystal\ndef "
    end
  end

  it "notes the macro at a generated def's use site" do
    with_client(MACRO_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "foo.name", 4).should eq "```crystal\ndef Foo#name()\n```\n\n→ `String`\n\ngenerated by `property`"
    end
  end
end

private UNRESOLVED_APP = {
  "src/app.cr" => <<-CR,
    class Base
    end

    class Sub < Base
      property name = "x"
    end

    class User
      def run(b : Base, p : Proc(Int32))
        b.name = "y"
        p.call
      end
    end
    CR
}

describe "hover without a matching declaration" do
  it "names the receiver instead of claiming a built-in" do
    with_client(UNRESOLVED_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      # The setter exists on Sub, not on the receiver's type (a
      # non-abstract class does not dispatch to subclasses); its value
      # gives the type.
      c.hover!("src/app.cr", "b.name = ", 2).should eq "```crystal\nBase#name= : String\n```\n\nno declaration found on `Base`"
      # No declaration anywhere: a compiler-defined method.
      c.hover!("src/app.cr", "p.call", 2).should contain "compiler-defined (no source declaration)"
    end
  end

  it "types `T.allocate` as `T` and calls the method compiler-defined" do
    with_client({"src/app.cr" => <<-CR}, PRELUDE_FILES) do |c|
      class Foo
      end

      module Mod
      end

      al = Foo.allocate
      m = Mod.allocate
      CR
      c.open("src/app.cr")
      c.hover!("src/app.cr", "al = ").should contain "al : Foo\n"
      c.hover!("src/app.cr", "allocate").should contain "compiler-defined (no source declaration)"
      # Modules have no `allocate`: the call leaves `m` untyped.
      c.hover!("src/app.cr", "m = Mod").should_not contain "m :"
    end
  end
end

describe "hover with heredoc literals and interpolations" do
  # Regression coverage for #44.
  it "infers collection constants, def returns, and interpolated locals/calls inside heredocs" do
    files = {"src/app.cr" => <<-'SRC'}
      SINGLE = {
        "src/nav.cr" => <<-CR,
          class Shape
          end
          CR
      }

      MULTI = {
        "a.cr" => <<-A,
          one
          A
        "b.cr" => <<-B,
          two
          B
      }

      def render(count : Int32)
        <<-TEXT
          count=#{count.abs}
          TEXT
      end

      out_s = render(3)
      SRC
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "SINGLE").should contain "SINGLE : Hash(String, String)\n"
      c.hover!("src/app.cr", "MULTI").should contain "MULTI : Hash(String, String)\n"
      c.hover!("src/app.cr", "out_s").should contain "out_s : String\n"
      c.hover!("src/app.cr", "count.abs").should contain "count : Int32\n"
      c.hover!("src/app.cr", "count.abs", 6).should contain "def Int32#abs() : Int32"
    end
  end
end

describe "hover on extended module class methods" do
  # Regression coverage for #59.
  it "infers calls to new and sibling class methods in extended modules and separates include/extend summaries" do
    files = {"src/app.cr" => <<-CR}
      module ClassMethods
        def create(name : String)
          obj = new(name)
          obj
        end

        def default_name : String
          "default"
        end

        def fetch_name
          default_name
        end
      end

      module Dual
        def whoami
          self
        end
      end

      class User
        include Dual
        extend Dual
        extend ClassMethods

        getter name : String

        def initialize(@name : String)
        end
      end

      def test_extend
        a = User.create("alice")
        c = User.fetch_name
        inst = User.new("u").whoami
        cls = User.whoami
        {a, c, inst, cls}
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "a = User").should contain "a : User\n"
      c.hover!("src/app.cr", "c = User").should contain "c : String\n"
      c.hover!("src/app.cr", "inst = User").should contain "inst : User\n"
      c.hover!("src/app.cr", "cls = User").should contain "cls : User.class\n"
    end
  end
end

describe "hover on defaulted parameters" do
  # Regression coverage for #52.
  it "infers standalone unrestricted and chained defaults and omitted non-literal defaults at call sites" do
    files = {"src/app.cr" => <<-CR}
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
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "x = a").should contain "x : Int32\n"
      c.hover!("src/app.cr", "y = b").should contain "y : Int32\n"
      c.hover!("src/app.cr", "z = opts").should contain "z : Options\n"
      c.hover!("src/app.cr", "r = chained_defaults").should contain "r : Tuple(Int32, Int32, Options)\n"
    end
  end
end

describe "hover on op_assign and multi-target assigned ivars" do
  # Regression coverage for #53.
  it "infers lazy ||= ivars and multi-target ivar assignments" do
    files = {"src/app.cr" => <<-CR}
      class Service
        def run : String
          "ok"
        end
      end

      class LazyHolder
        def initialize
          @svc = nil
          @a, @b = 1, "hello"
        end

        def ensure_svc
          @svc ||= Service.new
          s = @svc
          x = @a
          y = @b
          {s, x, y}
        end
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "s = @svc").should contain "s : Service?\n"
      c.hover!("src/app.cr", "s = @svc", 4).should contain "@svc : Service?\n"
      c.hover!("src/app.cr", "x = @a").should contain "x : Int32\n"
      c.hover!("src/app.cr", "y = @b").should contain "y : String\n"
    end
  end
end

describe "hover on def-body assigned ivars via unified Infer fallback" do
  # Regression coverage for #54.
  it "infers constants, bare generics, fallback operators, and unannotated class helpers in initialize" do
    files = {"src/app.cr" => <<-CR}
      DEFAULT_PORT = 3000

      struct Config
        property size : Int32 = 1
      end

      module App
        def self.config
          Config.new
        end

        def self.fetch_env : String?
          nil
        end
      end

      class Holder(T)
        def initialize(@val : T)
        end
      end

      class Server
        def initialize
          @port = DEFAULT_PORT
          @box = Holder.new(1)
          @env = App.fetch_env || "development"
          @cfg = App.config
        end

        def inspect_all
          p = @port
          b = @box
          e = @env
          c = @cfg
          {p, b, e, c}
        end
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "p = @port").should contain "p : Int32\n"
      c.hover!("src/app.cr", "b = @box").should contain "b : Holder(Int32)\n"
      c.hover!("src/app.cr", "e = @env").should contain "e : String\n"
      c.hover!("src/app.cr", "c = @cfg").should contain "c : Config\n"
    end
  end
end

describe "hover on inline def-body macros" do
  # Regression coverage for #60 (and Marten-style extend ClassMethods from #59).
  it "expands @type templates in class methods and extended module methods per concrete receiver" do
    files = {"src/app.cr" => <<-CR}
      abstract class Base
        def self.make_helper
          {% begin %}
            {% if @type.abstract? %}
              raise "abstract"
            {% else %}
              {{ @type }}::Helper.new
            {% end %}
          {% end %}
        end
      end

      class User < Base
        class Helper
          def find : User?
            nil
          end
        end
      end

      class Post < Base
        class Helper
          def find : Post?
            nil
          end
        end
      end

      class QuerySet(M)
        def get(id : Int32) : M?
          nil
        end
      end

      module Querying
        macro included
          extend ClassMethods
        end

        module ClassMethods
          def get(id : Int32)
            default_queryset.get(id)
          end

          def default_queryset
            unscoped
          end

          def unscoped
            {% begin %}
              {% if @type.abstract? %}
                raise "abstract model"
              {% else %}
                {{ @type }}::ModelQuerySet.new
              {% end %}
            {% end %}
          end
        end
      end

      abstract class Model
        include Querying

        macro inherited
          class ModelQuerySet < QuerySet({{ @type }})
          end
        end
      end

      class GroupSetting < Model
      end

      def test_inline_def_macro
        h1 = User.make_helper
        u1 = User.make_helper.find
        h2 = Post.make_helper
        u2 = Post.make_helper.find
        g = GroupSetting.get(1)
        {h1, u1, h2, u2, g}
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "h1 = User").should contain "h1 : User::Helper\n"
      c.hover!("src/app.cr", "u1 = User").should contain "u1 : User?\n"
      c.hover!("src/app.cr", "h2 = Post").should contain "h2 : Post::Helper\n"
      c.hover!("src/app.cr", "u2 = Post").should contain "u2 : Post?\n"
      c.hover!("src/app.cr", "g = GroupSetting").should contain "g : GroupSetting?\n"
    end
  end

  it "expands @def reflection and fails closed on unsupported reflection or budget caps" do
    files = {"src/app.cr" => <<-CR}
      class Echo
        def describe(a : Int32, b : String)
          {% if @def.args.size == 2 %}
            {{ @def.name.stringify }}
          {% else %}
            0
          {% end %}
        end

        def uses_ivars
          {% begin %}
            {% for iv in @type.instance_vars %}
              {{ iv.name.stringify }}
            {% end %}
          {% end %}
        end

        def uses_run
          {{ run("echo", "hi") }}
        end

        def blows_budget
          {% begin %}
            {% for i in 0...50_000 %}
              x = {{ i }}
            {% end %}
            1
          {% end %}
        end
      end

      def test_def_reflection
        e = Echo.new
        d = e.describe(1, "x")
        iv = e.uses_ivars
        rn = e.uses_run
        bg = e.blows_budget
        {d, iv, rn, bg}
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "d = e.describe").should contain "d : String\n"
      c.hover!("src/app.cr", "iv = e.uses_ivars").should contain "```crystal\niv\n```"
      c.hover!("src/app.cr", "rn = e.uses_run").should contain "```crystal\nrn\n```"
      c.hover!("src/app.cr", "bg = e.blows_budget").should contain "```crystal\nbg\n```"
    end
  end

  it "binds generic type parameters, forall vars, and Tuple/NamedTuple T inside def-body macros" do
    files = {"src/app.cr" => <<-CR}
      struct Tuple
        def self.new(*args : *T)
          {% if @type.name(generic_args: false) == "Tuple" %}
            args
          {% else %}
            args
          {% end %}
        end

        def my_size
          {{ T.size }}
        end

        def my_last
          {% begin %}
            self[{{ T.size - 1 }}]
          {% end %}
        end

        def my_map(&)
          {% begin %}
            Tuple.new(
              {% for i in 0...T.size %}
                (yield self[{{ i }}]),
              {% end %}
            )
          {% end %}
        end
      end

      struct NamedTuple
        def my_keys
          {% begin %}
            {
              {% for key in T %}
                {{ key.symbolize }},
              {% end %}
            }
          {% end %}
        end

        def my_to_h
          {% if T.size == 0 %}
            {} of Symbol => NoReturn
          {% else %}
            {
              {% for key in T %}
                {{ key.symbolize }} => self[{{ key.symbolize }}],
              {% end %}
            }
          {% end %}
        end
      end

      module Boxed(E)
        def label_for(x : U) forall U
          {% if E < Int32 || E == Int32 %}
            {% if U <= String %}
              "int+str"
            {% else %}
              1
            {% end %}
          {% else %}
            nil
          {% end %}
        end
      end

      class IntBox
        include Boxed(Int32)
      end

      class StrBox
        include Boxed(String)
      end

      class Span(B, E)
        def begin_kind
          {% if B.nilable? %}
            nil
          {% else %}
            1
          {% end %}
        end
      end

      def test_generics
        tup = {1, "a"}
        sz = tup.my_size
        lst = tup.my_last
        mp = tup.my_map { |x| x.to_s }

        nt = {a: 1, b: "x"}
        ks = nt.my_keys
        hh = nt.my_to_h

        ib1 = IntBox.new.label_for("hi")
        ib2 = IntBox.new.label_for(true)
        sb = StrBox.new.label_for("hi")

        sp1 = Span(Int32, Int32).new.begin_kind
        sp2 = Span(Int32?, Int32).new.begin_kind
        {sz, lst, mp, ks, hh, ib1, ib2, sb, sp1, sp2}
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "sz = tup").should contain "sz : Int32\n"
      c.hover!("src/app.cr", "lst = tup").should contain "lst : String\n"
      c.hover!("src/app.cr", "mp = tup").should contain "mp : Tuple(String, String)\n"
      c.hover!("src/app.cr", "ks = nt").should contain "ks : Tuple(Symbol, Symbol)\n"
      c.hover!("src/app.cr", "hh = nt").should contain "hh : Hash(Symbol, Int32 | String)\n"
      c.hover!("src/app.cr", "ib1 = IntBox").should contain "ib1 : String\n"
      c.hover!("src/app.cr", "ib2 = IntBox").should contain "ib2 : Int32\n"
      c.hover!("src/app.cr", "sb = StrBox").should contain "sb : Nil\n"
      c.hover!("src/app.cr", "sp1 = Span").should contain "sp1 : Int32\n"
      c.hover!("src/app.cr", "sp2 = Span").should contain "sp2 : Nil\n"
    end
  end

  it "substitutes concrete generic ivars and preserves Pending pass-through yields in expanded def bodies" do
    files = {"src/app.cr" => <<-CR}
      struct Counter
        def succ : self
          self
        end

        def <(other : self) : Bool
          false
        end
      end

      struct MyRange(B, E)
        def initialize(@begin : B, @end : E)
        end

        def each(&) : Nil
          current = @begin
          {% if E == Nil %}
            while true
              {{ "yield current".id }}
              current = current.succ
            end
          {% else %}
            while current < @end
              {{ "yield current".id }}
              current = current.succ
            end
          {% end %}
        end

        def bsearch(&)
          mid = @begin
          {% for v in %w(mid) %}
            if {{ v.id }}.is_a?(Float64)
              return nil
            end
          {% end %}
          satisfied = nil
          if yield mid
            satisfied = mid
          end
          satisfied
        end
      end

      def forward_bsearch(r : MyRange(Counter, Counter), &)
        r.bsearch { |i| yield i }
      end

      def test_range(unknown_arg)
        r = MyRange(Counter, Counter).new(Counter.new, Counter.new)
        r.each do |idx|
          seen = idx
        end
        found = forward_bsearch(r) { |i| unknown_arg <= i }
        found
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "seen = idx").should contain "seen : Counter\n"
      c.hover!("src/app.cr", "found = forward_bsearch").should contain "found : Counter?\n"
    end
  end

  # Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).
  it "hovers reopened methods using previous_def and getters from both blocks" do
    files = {"src/app.cr" => <<-CR}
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
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "q = Queue.new").should contain("q : Queue")
      c.hover!("src/app.cr", "t = q.total").should contain("t : Int32")
    end
  end

  # #67: comments inside parameter lists must not break call resolution or return inference.
  it "resolves calls to defs with comments in their parameter lists" do
    files = {"src/app.cr" => <<-CR}
      class Route
        def self.with(
          id,
          # optional params
          node = nil,
          anchor : String? = nil,
        ) : String
          "/\#{id}"
        end
      end

      path = Route.with(id: 1)
      upper = path.upcase
      CR
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "path = Route").should contain("path : String\n")
      c.hover!("src/app.cr", "with(id: 1)").should contain("def Route.with(id, node = nil, anchor : String? = nil) : String")
    end
  end

  # #84: captured block-ivar parameters type `@ivar` and unannotated property getters.
  it "types ivars and property getters from captured block-ivar parameters" do
    files = {"src/app.cr" => <<-CR}
      struct Proc(*T, R)
        def call(*args : *T) : R
        end
      end

      class Config
        property hook
        property cb
        class_property chook

        def hook(&@hook : Int32 ->)
        end

        def set_cb(&@cb)
        end

        def set_chook(&@@chook : String -> Bool)
        end
      end

      class StrictConfig
        getter ready

        def initialize(&@ready : Int32 -> String)
        end
      end

      def run(cfg : Config, strict : StrictConfig)
        h = cfg.hook
        cfg.hook.try &.call(1)
        b = cfg.cb
        c = Config.chook
        r = strict.ready
        res = r.call(1)
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "h = cfg.hook").should contain("h : Proc(Int32, Nil)?\n")
      c.hover!("src/app.cr", "b = cfg.cb").should contain("b : Proc(Nil)?\n")
      c.hover!("src/app.cr", "c = Config.chook").should contain("c : Proc(String, Bool)?\n")
      c.hover!("src/app.cr", "r = strict.ready").should contain("r : Proc(Int32, String)\n")
      c.hover!("src/app.cr", "res = r.call").should contain("res : String\n")
      c.locations("textDocument/definition", "src/app.cr", "try &.call").should_not be_empty
      c.locations("textDocument/definition", "src/app.cr", "call(1)").should_not be_empty
    end
  end

  # #72: macro-emitted and hand-written methods referencing inherited generic type
  # parameters substitute the concrete type argument across returns, params, blocks, and bodies.
  it "substitutes inherited generic type parameters in macro-emitted and subclass methods" do
    files = {"src/app.cr" => <<-CR}
      module PrimaryKeyQueryable(T)
        macro included
          def self.find(id) : T
            new.find(id)
          end

          def self.first_with(sample : T) : T
            sample
          end

          def find(id) : T
            T.new
          end

          def each_item(& : T ->) : Nil
          end
        end
      end

      class User
        def nickname : String
          "alice"
        end
      end

      class UserQuery
        include PrimaryKeyQueryable(User)

        def build_direct
          T.new
        end
      end

      def run
        u = UserQuery.find(1)
        n = u.nickname
        u2 = UserQuery.first_with(u)
        direct = UserQuery.new.build_direct
        UserQuery.new.each_item do |item|
          item_nick = item.nickname
        end
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "u = UserQuery.find").should contain("u : User\n")
      c.hover!("src/app.cr", "n = u.nickname").should contain("n : String\n")
      c.hover!("src/app.cr", "u2 = UserQuery.first_with").should contain("u2 : User\n")
      c.hover!("src/app.cr", "direct = UserQuery").should contain("direct : User\n")
      c.hover!("src/app.cr", "item_nick = item.nickname").should contain("item_nick : String\n")
    end
  end

  # #69: built-in accessors (`getter`, `property`, `getter?`) emitted inside a user macro
  # must resolve via ivar lookup (not summarize the call node as `NoReturn`) and find
  # ivars initialized in concrete subclasses of an abstract parent.
  it "types macro-emitted built-in accessors and inherited subclass ivars" do
    files = {"src/app.cr" => <<-CR}
      module Assignable
        macro needs(decl)
          getter {{ decl.var }}
          {% ASSIGNS << decl %}
        end

        macro flag_need(decl)
          getter? {{ decl.var }}
        end
      end

      abstract class MainLayout
        include Assignable
        ASSIGNS = [] of Nil
        needs current_user : String?
      end

      class ShowPage < MainLayout
        ASSIGNS = [current_user : String?] of Nil
        needs title : String
        flag_need published : Bool

        def initialize(@current_user : String? = nil, @title : String = "", @published : Bool = false)
        end

        def render
          me = current_user
          t = title.upcase
          pub = published?
        end
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "me = current_user").should contain("me : String?\n")
      c.hover!("src/app.cr", "t = title.upcase").should contain("t : String\n")
      c.hover!("src/app.cr", "pub = published?").should contain("pub : Bool\n")
      c.hover!("src/app.cr", "upcase").should contain("def String#upcase")
    end
  end
end
