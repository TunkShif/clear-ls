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

private def lead_hover(c, path, needle, shift = 0) : String?
  u = c.uri(path)
  h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos(path, needle, shift)})
  h.raw.nil? ? nil : h["contents"]["value"].as_s
end

private def check_leading_def(prefix : String, def_first : Bool)
  # A loose file (no shard.yml) and the same text as a project's target.
  [{"loose/foo.cr", {"loose/foo.cr" => prefix + LEADING_DEF}},
   {"src/app.cr", {"shard.yml" => "name: app\nversion: 0.1.0\ntargets:\n  app:\n    main: src/app.cr\n",
                   "src/app.cr" => prefix + LEADING_DEF}}].each do |path, files|
    c = FeatureClient.new(files, PRELUDE_FILES)
    begin
      u = c.open(path)
      lead_hover(c, path, "a + b").not_nil!.should contain("a") if def_first
      lead_hover(c, path, "foo =").not_nil!.should contain("foo : Int32")
      lead_hover(c, path, "bar =").not_nil!.should contain("bar : String")
      lead_hover(c, path, "add 1").not_nil!.should contain("→ `Int32`")
      lead_hover(c, path, "add \"foo\"").not_nil!.should contain("→ `String`")
      lead_hover(c, path, "a + b").not_nil!.should contain("a") unless def_first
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

private def fb_hover(c, needle, shift = 0) : String?
  u = c.open("src/fb.cr")
  h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/fb.cr", needle, shift)})
  h.raw.nil? ? nil : h["contents"]["value"].as_s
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

private def gap_hover(c, needle, shift = 0) : String?
  u = c.open("src/g.cr")
  h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/g.cr", needle, shift)})
  h.raw.nil? ? nil : h["contents"]["value"].as_s
end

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

private def hover_text(c, path, needle, shift = 0) : String
  u = c.open(path)
  h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos(path, needle, shift)})
  h["contents"]["value"].as_s
end

private def hover_at(c, needle, shift = 0) : String
  u = c.open("src/calls.cr")
  h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/calls.cr", needle, shift)})
  h["contents"]["value"].as_s
end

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

private def type_doc_hover(c, path, needle) : String
  h = c.request("textDocument/hover", {textDocument: {uri: c.uri(path)}, position: c.pos(path, needle, 2)})
  h["contents"]["value"].as_s
end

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
      hover_text(c, "src/flow.cr", "x.size").should start_with("```crystal\nx : String\n```")
      hover_text(c, "src/flow.cr", "x = 1").should contain("x : Int32")
      hover_text(c, "src/flow.cr", "line.size\n  end").should contain("line : String\n")
      hover_text(c, "src/flow.cr", "line.size\n  y").should contain("line : String?")
      hover_text(c, "src/flow.cr", "y.abs").should contain("y : Int32\n")
      hover_text(c, "src/flow.cr", "y.upcase").should contain("y : String\n")
    end
  end
end

describe "hover on overloaded calls" do
  it "hovers the viable overloads of a call" do
    with_client(CALLS_APP, PRELUDE_FILES) do |c|
      h = hover_at(c, "gets(10)")
      h.should contain("def IO#gets(limit : Int, chomp : Bool = false)")
      h.should_not contain("delimiter")
      h = hover_at(c, "gets(value)")
      h.scan("def IO#gets").size.should eq 4
      h = hover_at(c, "gets(\"END\"")
      h.should contain("def IO#gets(delimiter : String, chomp = false)")
      h.scan("def IO#gets").size.should eq 1
    end
  end
end

describe "declaration hover" do
  it "hovers ivars, cvars, and def headers" do
    with_client(FEEDBACK_APP, PRELUDE_FILES) do |c|
      fb_hover(c, "@count\n").not_nil!.should contain("@count : Int32")
      fb_hover(c, "@count : Int32").not_nil!.should contain("instance variable of `Counter`")
      fb_hover(c, "@label : String)").not_nil!.should contain("@label : String")
      fb_hover(c, "@@instances\n    new").not_nil!.should contain("class variable")
      h = fb_hover(c, "build").not_nil!
      h.should contain("def Counter.build(label : String) : Counter")
      h.should contain("Builds a counter.")
      fb_hover(c, "self.build").not_nil!.should contain("`self` is `Counter.class`")
      fb_hover(c, "bump : Int32").not_nil!.should contain("def Counter#bump() : Int32")
      fb_hover(c, "self.label").not_nil!.should contain("self : Counter\n")
      fb_hover(c, "self.build(\"x").not_nil!.should contain("self : Counter.class")
      fb_hover(c, "self.make\n").not_nil!.should contain("self : Counter.class")
    end
  end
end

describe "hover coverage gaps" do
  it "hovers inferred but previously unhandled positions" do
    with_client(HOVER_GAPS_APP, PRELUDE_FILES) do |c|
      gap_hover(c, "first,").not_nil!.should contain("first : Int32")
      gap_hover(c, "second =").not_nil!.should contain("second : String")
      gap_hover(c, "call(1)").not_nil!.should contain("call : Int32")
      gap_hover(c, "w =").not_nil!.should contain("w : Int32")
      gap_hover(c, "red?").not_nil!.should contain("red? : Bool")
      gap_hover(c, "q =").not_nil!.should contain("q : Bool")
      gap_hover(c, "1_u8").not_nil!.should contain("UInt8")
      gap_hover(c, "name:").not_nil!.should contain("name : String")
      gap_hover(c, "+= 1").not_nil!.should contain("+= : Int32")
      gap_hover(c, "scale :").not_nil!.should contain("scale : Int32")
      gap_hover(c, "property").not_nil!.should contain("def Point#x() : Int32")
      gap_hover(c, "property").not_nil!.should contain("def Point#x=(x : Int32)")
    end
  end
end

describe "hover on a reopened type" do
  it "takes the doc from the first declaration that has one" do
    c = FeatureClient.new({"src/app.cr" => TYPE_DOC_SRC})
    begin
      c.open("src/app.cr")
      md = type_doc_hover(c, "src/app.cr", "= Thing")
      md.should start_with("```crystal\nclass Thing < Base\n```")
      md.should contain("The documented reopening.")
      md.should_not contain("Second doc")
      md.should contain("_3 declarations_")

      md = type_doc_hover(c, "src/app.cr", "= Other")
      md.should contain("Documented first.")
      md.should_not contain("Later doc")

      md = type_doc_hover(c, "src/app.cr", "= Bare")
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
      ffi_hover(c, "sizeof").not_nil!.should eq "```crystal\nsizeof(type : Class) : Int32\n```\n\nbuilt into the compiler\n\nReturns the size of the given type as number of bytes."
      ffi_hover(c, "pointerof").not_nil!.should start_with("```crystal\npointerof(variable : T) : Pointer(T) forall T\n```")
      ffi_hover(c, "is_a?").not_nil!.should eq "```crystal\ndef Object#is_a?(type : Class) : Bool\n```\n\nbuilt into the compiler\n\nReturns `true` if `self` inherits or includes *type*.\n\n→ `Bool`"
    end
  end

  it "hovers Void and NoReturn" do
    with_client(PSEUDO_APP, PSEUDO_STD) do |c|
      c.open("src/app.cr")
      ffi_hover(c, "Void*").not_nil!.should eq "```crystal\nstruct Void\n```\n\nbuilt into the compiler\n\nSimilar in usage to `Nil`. `Void` is preferred for C lib bindings."
      ffi_hover(c, "NoReturn").not_nil!.should start_with("```crystal\nstruct NoReturn\n```")
    end
  end

  it "prints Pointer(Void) and types a `: Void` call as Nil" do
    with_client(PSEUDO_APP, PSEUDO_STD) do |c|
      c.open("src/app.cr")
      ffi_hover(c, "raw =").not_nil!.should start_with("```crystal\nraw : Pointer(Void)\n```")
      ffi_hover(c, "n = ").not_nil!.should start_with("```crystal\nn : Nil\n```")
    end
  end

  it "keeps a user's own Void" do
    files = {"src/app.cr" => "struct Void\nend\n\nx = Pointer(Void).null\n"}
    with_client(files, PSEUDO_STD) do |c|
      c.open("src/app.cr")
      ffi_hover(c, "Void)").not_nil!.should eq "```crystal\nstruct Void\n```"
    end
  end
end
