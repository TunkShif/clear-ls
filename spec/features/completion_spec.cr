require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

IMPLICIT_HEAD = <<-CR
  class Itm
    getter name : String = "x"
    getter rank : Int32 = 1
  end

  def run(items : Array(Itm), s : String)

  CR

# One half-typed line per file: the user edits one place at a time, and a
# bare `when .` swallows the following `end`.
private def complete_line(line : String, shift : Int32) : Array(String)
  src = IMPLICIT_HEAD + "  #{line}\n  nil\nend\n"
  with_client({"src/i.cr" => src}, PRELUDE_FILES) do |c|
    c.completion_items("src/i.cr", c.pos("src/i.cr", line, shift)).map(&.["label"].as_s)
  end
end

private def labels(res : JSON::Any) : Array(String)
  res["items"].as_a.map(&.["label"].as_s)
end

# Opens a fresh client whose buffer has *insert* typed at *needle*, and
# completes right after it.
private def complete_after(path : String, needle : String, insert : String) : JSON::Any
  c = FeatureClient.new(TYPED_APP, PRELUDE_FILES)
  uri = c.open(path)
  pos = c.pos(path, needle, needle.rstrip('\n').size)
  c.notify("textDocument/didChange", {
    textDocument:   {uri: uri, version: 99},
    contentChanges: [{range: {start: pos, end: pos}, text: insert}],
  })
  lines = insert.split('\n')
  line = pos[:line] + lines.size - 1
  col = lines.size == 1 ? pos[:character] + insert.size : lines.last.size
  c.request("textDocument/completion", {textDocument: {uri: uri}, position: {line: line, character: col}})
ensure
  c.try(&.cleanup)
end

private def complete_in(source : String) : Array(JSON::Any)
  text, pos = split_cursor(source, "|")
  c = FeatureClient.new({"src/calls.cr" => text}, PRELUDE_FILES)
  c.completion_items("src/calls.cr", pos)
ensure
  c.try(&.cleanup)
end

describe "completion on inferred types" do
  it "completes members of inferred receivers" do
    with_client(TYPED_APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      res = complete_after("src/app.cr", "x = \n", "first.")
      ls = labels(res)
      ls.should contain("name")
      ls.should contain("label")
      ls.should contain("to_s") # from Object
      ls.should_not contain("initialize")
      item = res["items"].as_a.find! { |i| i["label"] == "label" }
      item["detail"].should eq "label(prefix : String) : String"
      item["documentation"]["value"].should eq "Display string."
      item["kind"].should eq 2
    end
  end

  it "completes with a prefix, on chains, and on classes" do
    with_client(TYPED_APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      labels(complete_after("src/app.cr", "x = \n", "count.ab")).should eq ["abs"]
      ls = labels(complete_after("src/app.cr", "x = \n", "names.first."))
      ls.should contain("upcase")
      ls = labels(complete_after("src/app.cr", "x = \n", "User."))
      ls.should contain("build")
      ls.should contain("new")
      ls.should_not contain("label")
    end
  end

  it "completes locals, self methods, constants, and paths" do
    with_client(TYPED_APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      res = c.request("textDocument/completion", {textDocument: {uri: u}, position: c.pos("src/app.cr", "x = ", 4)})
      items = res["items"].as_a
      first = items.find! { |i| i["label"] == "first" }
      first["detail"].should eq "App::User"
      first["kind"].should eq 6
      labels(res).should contain("users")
      labels(res).should_not contain("x = ")
      ls = labels(complete_after("src/app.cr", "x = \n", "App::"))
      ls.should eq ["User"]
      ls = labels(complete_after("src/app.cr", "x = \n", "Us"))
      ls.should contain("User")
    end
  end

  it "completes methods of the `with x yield` receiver inside its block" do
    app = {"src/w.cr" => <<-CR}
      class Builder
        def add_item(x : Int32) : Int32
          x
        end
        def build(&)
          with self yield
        end
      end
      Builder.new.build do
        ad
      end
      CR
    with_client(app, PRELUDE_FILES) do |c|
      u = c.open("src/w.cr")
      res = c.request("textDocument/completion", {textDocument: {uri: u}, position: c.pos("src/w.cr", "  ad\n", 4)})
      labels(res).should contain("add_item")
    end
  end

  it "completes only what every member of a union responds to" do
    app = {"src/u.cr" => <<-CR}
      class Foo
        def shared_m : Int32
          1
        end
      end
      class Bar < Foo
        def only_bar : Int32
          1
        end
      end
      class Baz < Foo; end
      x = rand > 0.5 ? Bar.new : Baz.new
      x.s
      y = rand > 0.5 ? Bar.new : nil
      y.o
      CR
    with_client(app, PRELUDE_FILES) do |c|
      u = c.open("src/u.cr")
      res = c.request("textDocument/completion", {textDocument: {uri: u}, position: c.pos("src/u.cr", "x.s", 3)})
      labels(res).should contain("shared_m")
      res = c.request("textDocument/completion", {textDocument: {uri: u}, position: c.pos("src/u.cr", "x.s", 2)})
      labels(res).should_not contain("only_bar")
      # Nilable unions still offer the non-nil member's methods.
      res = c.request("textDocument/completion", {textDocument: {uri: u}, position: c.pos("src/u.cr", "y.o", 3)})
      labels(res).should contain("only_bar")
    end
  end

  it "completes instance variables" do
    with_client(TYPED_APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      res = complete_after("src/app.cr", "prefix + name\n", "\n      @")
      ls = labels(res)
      ls.should contain("@age")
      ls.should contain("@name")
    end
  end
end

describe "flow-sensitive completion" do
  it "completes with types at the cursor" do
    with_client(FLOW_APP, PRELUDE_FILES) do |c|
      u = c.open("src/flow.cr")
      res = c.request("textDocument/completion", {textDocument: {uri: u}, position: c.pos("src/flow.cr", "z = ", 4)})
      items = res["items"].as_a
      items.find! { |i| i["label"] == "x" }["detail"].should eq "String"
      items.find! { |i| i["label"] == "y" }["detail"].should eq "Int32 | String"
    end
  end

  it "completes members of narrowed receivers" do
    with_client(FLOW_APP, PRELUDE_FILES) do |c|
      u = c.open("src/flow.cr")
      res = c.request("textDocument/completion", {textDocument: {uri: u}, position: c.pos("src/flow.cr", "size\n  end", 0)})
      ls = res["items"].as_a.map(&.["label"].as_s)
      ls.should contain("upcase")
    end
  end
end

describe "named-argument completion" do
  it "offers parameter names of the viable overloads" do
    items = complete_in("def run(io : IO)\n  io.gets(li|)\nend\n")
    items.first["label"].should eq "limit:"
    items.first["insertText"].should eq "limit: "
    labels = complete_in("def run(io : IO)\n  io.gets(|)\nend\n").map(&.["label"].as_s)
    labels.should contain("chomp:")
    labels.should contain("delimiter:")
    # Already given names are not offered again.
    labels = complete_in("def run(io : IO)\n  io.gets(chomp: true, |)\nend\n").map(&.["label"].as_s)
    labels.should_not contain("chomp:")
    labels.should contain("limit:")
    # Not inside an argument value.
    labels = complete_in("def run(io : IO, x : Int32)\n  io.gets(x.ab|)\nend\n").map(&.["label"].as_s)
    labels.should_not contain("limit:")
  end
end

describe "completion order" do
  it "lists own methods before Object methods and operators" do
    c = FeatureClient.new(FEEDBACK_APP, PRELUDE_FILES)
    uri = c.open("src/fb.cr")
    pos = c.pos("src/fb.cr", "x = \n", 4)
    c.notify("textDocument/didChange", {textDocument: {uri: uri, version: 2}, contentChanges: [{range: {start: pos, end: pos}, text: "c."}]})
    res = c.request("textDocument/completion", {textDocument: {uri: uri}, position: {line: pos[:line], character: pos[:character] + 2}})
    labels = res["items"].as_a.sort_by(&.["sortText"].as_s).map(&.["label"].as_s)
    own = labels.index!("bump")
    labels.index!("label").should be < labels.index!("to_s")
    own.should be < labels.index!("to_s")                # Object method
    labels.index!("to_s").should be < labels.index!("+") # operator last
    labels.last.should eq "+"
  ensure
    c.try(&.cleanup)
  end
end

describe "self in type bodies" do
  it "completes class methods on self outside defs" do
    src = "class Counter\n  def self.make : Counter\n    new\n  end\n\n  def bump : Int32\n    1\n  end\n\n  x = self.\nend\n"
    c = FeatureClient.new({"src/s.cr" => src}, PRELUDE_FILES)
    uri = c.open("src/s.cr")
    res = c.request("textDocument/completion", {textDocument: {uri: uri}, position: {line: 9, character: 11}})
    labels = res["items"].as_a.map(&.["label"].as_s)
    labels.should contain("make")
    labels.should_not contain("bump")
  ensure
    c.try(&.cleanup)
  end
end

describe "implicit-receiver completion" do
  it "completes the block argument after &." do
    got = complete_line("a = items.map(&.)", 16)
    got.should contain("name")
    got.should contain("rank")
    got.should_not contain("each") # not Array's methods (the enclosing call)
    complete_line("b = items.map(&.na)", 18).should eq ["name"]
    got = complete_line("c = items.map(&.name.)", 21)
    got.should contain("upcase")
    got.should_not contain("rank")
  end

  it "completes the case subject after when ." do
    complete_line("case s\n  when .\n    1\n  end", 15).should contain("upcase")
  end
end

describe "setter and operator completion" do
  files = {
    "src/a.cr" => <<-CR,
      class Item
        property name = "foo"
        def +(other : Item) : Item; self; end
        def [](i : Int32) : Int32; i; end
      end
      item = Item.new
      item.nam
      [item].each &.nam
      item.
      CR
  }

  it "inserts `name = ` for the setter, keeps both visible" do
    c = FeatureClient.new(files, PRELUDE_FILES)
    begin
      u = c.open("src/a.cr")
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 6, character: 8}})
      items = r["items"].as_a.to_h { |i| {i["label"].as_s, i} }
      items["name"]["textEdit"]?.should be_nil
      # Optional fields are omitted, never null (Neovim indexes them).
      r["items"].as_a.each { |i| i.as_h.values.none?(&.raw.nil?).should be_true }
      setter = items["name="]
      setter["filterText"].should eq "name"
      setter["textEdit"]["newText"].should eq "name = "
      setter["textEdit"]["range"].should eq JSON.parse(%({"start":{"line":6,"character":5},"end":{"line":6,"character":8}}))
      # `&.name = v` is valid Crystal: same form.
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 7, character: 17}})
      r["items"].as_a.find(&.["label"].==("name=")).not_nil!["textEdit"]["newText"].should eq "name = "
    ensure
      c.cleanup
    end
  end

  it "writes binary and index operators in operator form" do
    c = FeatureClient.new(files, PRELUDE_FILES)
    begin
      u = c.open("src/a.cr")
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 8, character: 5}})
      items = r["items"].as_a.to_h { |i| {i["label"].as_s, i} }
      plus = items["+"]
      plus["textEdit"]["newText"].should eq " + "
      # Replaces the dot: `item.` → `item + `.
      plus["textEdit"]["range"]["start"].should eq JSON.parse(%({"line":8,"character":4}))
      items["[]"]["textEdit"]["newText"].should eq "[]"
      items["[]"]["insertTextFormat"]?.should be_nil # no snippet support advertised
    ensure
      c.cleanup
    end
  end

  it "keeps method names when setterSnippets is off" do
    c = FeatureClient.new(files, PRELUDE_FILES)
    begin
      c.notify("workspace/didChangeConfiguration", {settings: {clearLs: {completion: {setterSnippets: false}}}})
      u = c.open("src/a.cr")
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 6, character: 8}})
      r["items"].as_a.find(&.["label"].==("name=")).not_nil!["textEdit"]?.should be_nil
    ensure
      c.cleanup
    end
  end
end

describe "completion on a narrowed return type" do
  it "completes the body type over a wider annotation" do
    source = <<-CR
      abstract class Storage
      end

      class Disk < Storage
        getter capacity = 1
      end

      class Holder
        @s : Disk?

        def storage : Storage
          if s = @s
            s
          else
            Disk.new
          end
        end
      end

      def run(h : Holder)
        h.storage.|
      end
      CR
    complete_in(source).map(&.["label"].as_s).should contain("capacity")
  end
end

describe "macro completion" do
  it "offers macros on type receivers, not on instances" do
    src = <<-CR
      class Object
        macro obj_helper(x)
        end
      end
      class Box
        macro make(x)
        end
        macro [](x)
        end
        macro inherited
        end
        def self.build : Box
          new
        end
        def fill : Int32
          1
        end
      end
      module Di
        macro provide(x)
        end
      end
      b = Box.new
      CR
    complete = ->(line : String) do
      text = src + "\n" + line + "\n"
      c = FeatureClient.new({"src/m.cr" => text}, PRELUDE_FILES)
      begin
        c.completion_items("src/m.cr", c.pos("src/m.cr", line, line.size)).map(&.["label"].as_s)
      ensure
        c.cleanup
      end
    end
    ls = complete.call("Box.")
    ls.should contain("make")
    ls.should contain("[]")
    ls.should contain("build")
    ls.should contain("obj_helper")
    ls.should_not contain("inherited")
    ls.should_not contain("fill")
    ls = complete.call("b.")
    ls.should contain("fill")
    ls.should_not contain("make")
    ls.should_not contain("obj_helper")
    complete.call("Di.pro").should eq ["provide"]
    complete.call("Di.").should contain("obj_helper")
  end

  it "offers macros on bare identifiers per the scope's self" do
    src = <<-CR
      class Object
        macro getter(x)
        end
        macro getter?(x)
        end
        macro property(x)
        end
      end
      class Widget
        macro own(x)
        end
        macro inherited
        end
        def self.cm : Int32
          1
        end
        def im : Int32
          1
        end
        gett
        cm
        im
        own
      end
      module Exp
        macro twice(x)
        end
        macro included
        end
        twi
        prop
        inc
      end
      class Inst
        macro twice(x)
        end
        def self.cm : Int32
          1
        end
        def im : Int32
          1
        end
        def test
          twi
          cm
          im
        end
        def self.test
          twi
          cm
        end
      end
      CR
    # *needle* is a unique text whose end (after `twi`/`cm` etc.) is the
    # cursor; `line` is the identifier to complete.
    complete = ->(needle : String, line : String) do
      c = FeatureClient.new({"src/m.cr" => src}, PRELUDE_FILES)
      begin
        pos = c.pos("src/m.cr", needle, needle.size)
        c.completion_items("src/m.cr", pos).map(&.["label"].as_s)
      ensure
        c.cleanup
      end
    end
    # class body: self is the metaclass — class-side defs and macros.
    ls = complete.call("  gett", "gett")
    ls.should contain("getter")
    ls.should contain("getter?")
    complete.call("  own", "own").should contain("own")
    complete.call("  cm", "cm").should contain("cm")
    complete.call("  im", "im").should_not contain("im")
    complete.call("  own", "own").should_not contain("inherited")
    # module body: own macros plus Object's macros (modules); hook
    # macros stay out.
    complete.call("  twi", "twi").should contain("twice")
    complete.call("  prop", "prop").should contain("property")
    complete.call("  inc", "inc").should_not contain("included")
    # instance def body: own macros via the class, instance defs.
    complete.call("def test\n    twi", "twi").should contain("twice")
    complete.call("def test\n    twi\n    cm\n    im", "im").should contain("im")
    complete.call("def test\n    twi\n    cm", "cm").should_not contain("cm")
    # `def self.x` body: self is the metaclass again.
    ls = complete.call("self.test\n    twi", "twi")
    ls.should contain("twice")
    ls = complete.call("self.test\n    twi\n    cm", "cm")
    ls.should contain("cm")
  end
end

describe "block completion of mixed-overload methods" do
  src = <<-CR
    class Bag
      def each(& : Int32 ->)
        yield 1
      end
      def each : Int32
        1
      end
      def each_slice(n : Int32, & : Int32 ->)
        yield n
      end
      def each_slice(n : Int32) : Int32
        n
      end
      def map(& : Int32 -> U) forall U
        yield 1
      end
    end
    b = Bag.new
    b.
    b.ea()
    [b].each &.ea
    b.ea
    CR
  snippets = {completion: {completionItem: {snippetSupport: true}}}
  files = {"src/b.cr" => src}

  it "offers a `name { … }` item next to the plain name" do
    c = FeatureClient.new(files, PRELUDE_FILES, text_document_caps: snippets)
    begin
      u = c.open("src/b.cr")
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 18, character: 2}})
      sorted = r["items"].as_a.sort_by(&.["sortText"].as_s)
      labels = sorted.map(&.["label"].as_s)
      labels.index!("each { … }").should eq labels.index!("each") + 1
      each = r["items"].as_a.find(&.["label"].==("each")).not_nil!
      each["textEdit"]?.should be_nil
      each["insertTextFormat"]?.should be_nil
      each["detail"].as_s.should_not contain '&'
      block = r["items"].as_a.find(&.["label"].==("each { … }")).not_nil!
      block["insertTextFormat"].should eq 2
      block["filterText"].should eq "each"
      block["textEdit"]["newText"].as_s.should start_with "each { |"
      block["detail"].as_s.should start_with "each(&"
      # `each_slice(n, &)` has no block overload callable without an
      # argument: no variant, no snippet on the plain item, full overload count.
      labels.should_not contain "each_slice { … }"
      each_slice = r["items"].as_a.find(&.["label"].==("each_slice")).not_nil!
      each_slice["textEdit"]?.should be_nil
      each_slice["detail"].as_s.should eq "each_slice(n : Int32) : Int32  (+1 overloads)"
      # `map` is block-only: one item, still the old form.
      r["items"].as_a.find(&.["label"].==("map")).not_nil!["textEdit"]["newText"].as_s.should start_with "map { |"
      labels.should_not contain "map { … }"
      # A prefix keeps both items.
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 21, character: 4}})
      labels = r["items"].as_a.map(&.["label"].as_s)
      labels.should contain "each"
      labels.should contain "each { … }"
      # After `&.` and before `(`: never a block item, full overload count kept.
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 20, character: 13}})
      r["items"].as_a.none? { |i| i["label"].as_s.ends_with?("{ … }") }.should be_true
      r["items"].as_a.find(&.["label"].==("each")).not_nil!["detail"].as_s.should contain "(+1 overloads)"
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 19, character: 4}})
      r["items"].as_a.none? { |i| i["label"].as_s.ends_with?("{ … }") }.should be_true
    ensure
      c.cleanup
    end
  end

  it "needs snippet support and the blockSnippets setting" do
    c = FeatureClient.new(files, PRELUDE_FILES)
    begin
      u = c.open("src/b.cr")
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 18, character: 2}})
      r["items"].as_a.none? { |i| i["label"].as_s.ends_with?("{ … }") }.should be_true
      r["items"].as_a.find(&.["label"].==("each")).not_nil!["detail"].as_s.should contain "(+1 overloads)"
    ensure
      c.cleanup
    end
    c = FeatureClient.new(files, PRELUDE_FILES, text_document_caps: snippets)
    begin
      c.notify("workspace/didChangeConfiguration", {settings: {clearLs: {completion: {blockSnippets: false}}}})
      u = c.open("src/b.cr")
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 18, character: 2}})
      r["items"].as_a.none? { |i| i["label"].as_s.ends_with?("{ … }") }.should be_true
      r["items"].as_a.find(&.["label"].==("each")).not_nil!["detail"].as_s.should contain "(+1 overloads)"
    ensure
      c.cleanup
    end
  end

  # #66: bare `self` and `with x yield` completion keeps block snippets and
  # reports accurate overload counts whether or not a companion item is emitted.
  it "offers block snippets and accurate overload counts on bare self and `with x yield` calls" do
    dsl = <<-CR
      class Page
        def div(**attributes, &block) : Nil
          yield
        end

        def div(**attributes) : Nil
        end

        def div(attributes : NamedTuple | Hash, &block) : Nil
          yield
        end

        def div(attributes : NamedTuple | Hash) : Nil
        end

        def wrap(&) : Nil
          yield
        end

        def render(x : Int32, &) : Nil
          yield x
        end

        def render(x : Int32) : Nil
        end

        def self.build(&) : Nil
          with new yield
        end

        def inside_self
          
          di()
        end

        def shadowed
          div = 1
          di
        end
      end

      Page.build do
        
      end
      CR
    dsl_files = {"src/p.cr" => dsl}

    # Braces style with snippet + insertTextMode support
    c = FeatureClient.new(dsl_files, PRELUDE_FILES, text_document_caps: SNIPPET_CAPS)
    begin
      u = c.open("src/p.cr")
      # Bare inside `def inside_self`
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 31, character: 4}})
      sorted = r["items"].as_a.sort_by(&.["sortText"].as_s)
      ls = sorted.map(&.["label"].as_s)
      ls.index!("div { … }").should eq ls.index!("div") + 1
      div_plain = sorted.find(&.["label"].==("div")).not_nil!
      div_plain["textEdit"]?.should be_nil
      div_plain["detail"].as_s.should eq "div(**attributes) : Nil  (+1 overloads)"
      div_block = sorted.find(&.["label"].==("div { … }")).not_nil!
      div_block["insertTextFormat"].should eq 2
      div_block["filterText"].should eq "div"
      div_block["textEdit"]["newText"].as_s.should eq "div { $0 }"
      div_block["detail"].as_s.should eq "div(**attributes, &block) : Nil  (+1 overloads)"
      div_block["insertTextMode"]?.should be_nil
      wrap = sorted.find(&.["label"].==("wrap")).not_nil!
      wrap["insertTextFormat"].should eq 2
      wrap["textEdit"]["newText"].as_s.should eq "wrap { $0 }"
      ls.should_not contain "wrap { … }"
      # `render` requires a positional argument on its block overload: no
      # companion item, and full overload count is preserved.
      ls.should_not contain "render { … }"
      render_item = sorted.find(&.["label"].==("render")).not_nil!
      render_item["textEdit"]?.should be_nil
      render_item["detail"].as_s.should eq "render(x : Int32) : Nil  (+1 overloads)"

      # Lookahead before `(` suppresses the block variant and restores full count.
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 32, character: 6}})
      r["items"].as_a.none? { |i| i["label"].as_s.ends_with?("{ … }") }.should be_true
      r["items"].as_a.find(&.["label"].==("div")).not_nil!["detail"].as_s.should eq "div(**attributes) : Nil  (+3 overloads)"

      # Local shadowing `div` suppresses both the method and its block variant.
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 37, character: 6}})
      r["items"].as_a.none? { |i| i["label"].as_s == "div { … }" }.should be_true
      r["items"].as_a.find(&.["label"].==("div")).not_nil!["kind"].should eq 6

      # Bare inside `Page.build do` (`with new yield`)
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 42, character: 2}})
      ls = r["items"].as_a.map(&.["label"].as_s)
      ls.should contain "div"
      ls.should contain "div { … }"
      r["items"].as_a.find(&.["label"].==("div { … }")).not_nil!["textEdit"]["newText"].as_s.should eq "div { $0 }"
      r["items"].as_a.find(&.["label"].==("wrap")).not_nil!["textEdit"]["newText"].as_s.should eq "wrap { $0 }"

      # `blockStyle = "do"`: zero-arg block has no trailing space after `do` and sets adjustIndentation.
      c.notify("workspace/didChangeConfiguration", {settings: {clearLs: {completion: {blockStyle: "do"}}}})
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 42, character: 2}})
      div_do = r["items"].as_a.find(&.["label"].==("div { … }")).not_nil!
      div_do["textEdit"]["newText"].as_s.should eq "div do\n\t$0\nend"
      div_do["insertTextMode"].should eq 2
      wrap_do = r["items"].as_a.find(&.["label"].==("wrap")).not_nil!
      wrap_do["textEdit"]["newText"].as_s.should eq "wrap do\n\t$0\nend"
      wrap_do["insertTextMode"].should eq 2

      # With `blockSnippets: false`, no companion item and full overload count (`+3`).
      c.notify("workspace/didChangeConfiguration", {settings: {clearLs: {completion: {blockSnippets: false}}}})
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 42, character: 2}})
      r["items"].as_a.none? { |i| i["label"].as_s.ends_with?("{ … }") }.should be_true
      r["items"].as_a.find(&.["label"].==("div")).not_nil!["detail"].as_s.should eq "div(**attributes) : Nil  (+3 overloads)"
      r["items"].as_a.find(&.["label"].==("wrap")).not_nil!["textEdit"]?.should be_nil
    ensure
      c.cleanup
    end

    # Without snippet support: full overload count is kept.
    c = FeatureClient.new(dsl_files, PRELUDE_FILES)
    begin
      u = c.open("src/p.cr")
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 42, character: 2}})
      r["items"].as_a.none? { |i| i["label"].as_s.ends_with?("{ … }") }.should be_true
      r["items"].as_a.find(&.["label"].==("div")).not_nil!["detail"].as_s.should eq "div(**attributes) : Nil  (+3 overloads)"
    ensure
      c.cleanup
    end
  end
end

# `patched_node` parses only the def holding the cursor (a full parse costs
# 18-22 ms per keystroke on a 1,250-line file). Code outside a def still
# needs the whole tree, so it keeps the full parse.
describe "completion on a partially parsed buffer" do
  it "completes a receiver local to the enclosing def" do
    ls = complete_in(<<-CR).map(&.["label"].as_s)
      class Itm
        getter name : String = "x"
        getter rank : Int32 = 1
      end

      def other(a : Itm)
        a.rank
      end

      def run(a : Itm)
        a.|
      end
      CR
    ls.should contain("name")
    ls.should contain("rank")
    ls.should_not contain("initialize")
  end

  it "completes a receiver at file level, outside any def" do
    ls = complete_in(<<-CR).map(&.["label"].as_s)
      class Itm
        getter name : String = "x"
      end

      def other(a : Itm)
        a.name
      end

      it = Itm.new
      it.|
      CR
    ls.should contain("name")
  end

  it "keeps completing a def whose body does not close yet" do
    ls = complete_in(<<-CR).map(&.["label"].as_s)
      class Itm
        getter name : String = "x"
      end

      def run(a : Itm)
        a.|
      CR
    ls.should contain("name")
  end
end

describe "completion lookahead and named argument context" do
  snippets = {
    completion: {completionItem: {snippetSupport: true}},
  }

  it "suppresses block snippets before spaced do/{/( without tripping on identifiers or newlines" do
    src_with_cursor = ->(line : String) do
      <<-CR
        class Box
          def map(&block : Int32 -> Int32)
            yield 1
          end
        end

        def run(b : Box)
          #{line}
        end
        CR
    end

    has_block_snippet = ->(line : String) do
      text, pos = split_cursor(src_with_cursor.call(line))
      c = FeatureClient.new({"src/a.cr" => text}, PRELUDE_FILES, text_document_caps: snippets)
      begin
        u = c.open("src/a.cr")
        r = c.request("textDocument/completion", {textDocument: {uri: u}, position: pos})
        item = r["items"].as_a.find { |i| i["label"].as_s == "map" }.not_nil!
        item["insertTextFormat"]?.try(&.as_i) == 2
      ensure
        c.cleanup
      end
    end

    has_block_snippet.call("b.ma‸ do |x|\n    x\n  end").should be_false
    has_block_snippet.call("b.ma‸  { |x| x }").should be_false
    has_block_snippet.call("b.ma‸  ()").should be_false
    has_block_snippet.call("b.ma‸\n  {1, 2}").should be_true
    has_block_snippet.call("b.ma‸ done").should be_true
  end

  it "uses lexed argument boundaries for named argument completion" do
    complete_call = ->(call_line : String) do
      text, pos = split_cursor(<<-CR)
        def bar(x : Int32, y : Int32) : Int32
          x + y
        end

        def foo(a : String = "", count : Int32 = 0)
        end

        def run
          #{call_line}
        end
        CR
      c = FeatureClient.new({"src/a.cr" => text}, PRELUDE_FILES)
      begin
        u = c.open("src/a.cr")
        r = c.request("textDocument/completion", {textDocument: {uri: u}, position: pos})
        r["items"].as_a.map(&.["label"].as_s)
      ensure
        c.cleanup
      end
    end

    # Comma inside a string literal does not start a new argument.
    complete_call.call(%(foo("a,"‸))).should_not contain("count:")
    # Comma inside a nested call does not start a new argument of the outer call.
    complete_call.call(%(foo(bar(1, 2) + ‸))).should_not contain("count:")
    # A real outer comma after a string or nested call does start a new argument.
    complete_call.call(%(foo("a,", ‸))).should contain("count:")
    complete_call.call(%(foo(bar(1, 2), ‸))).should contain("count:")
  end

  # #71: bare implicit-self completion includes private methods/macros/constructors
  # of the enclosing type and its ancestors, while explicit receivers and `with` blocks
  # keep private methods hidden.
  it "includes private methods in bare implicit-self completion but hides them on explicit receivers" do
    complete_in_page = ->(instance_line : String, class_line : String) do
      text, pos = split_cursor(<<-CR)
        module Helpers
          private def helper_secret : Nil
          end
        end

        module ClassHelpers
          private def class_secret : Nil
          end
        end

        class Other
          private def other_secret : Nil
          end

          def other_public : Nil
          end

          def self.with_other(&)
            with new yield
          end
        end

        class Page
          include Helpers
          extend ClassHelpers

          private def initialize
          end

          private macro render_macro
          end

          private def render_user_info : Nil
          end

          def self.build
            #{class_line}
          end

          def content(other : Other) : Nil
            #{instance_line}
          end
        end
        CR
      c = FeatureClient.new({"src/page.cr" => text}, PRELUDE_FILES)
      begin
        u = c.open("src/page.cr")
        r = c.request("textDocument/completion", {textDocument: {uri: u}, position: pos})
        r["items"].as_a.map(&.["label"].as_s)
      ensure
        c.cleanup
      end
    end

    # Bare implicit self in instance method: own private def, included private def, private macro.
    inst = complete_in_page.call("render_‸", "")
    inst.should contain("render_user_info")
    inst.should contain("render_macro")
    complete_in_page.call("helper_‸", "").should contain("helper_secret")

    # Bare implicit self in class method: extended private def and private `new`.
    complete_in_page.call("", "class_‸").should contain("class_secret")
    complete_in_page.call("", "ne‸").should contain("new")

    # Explicit `self.` and `other.` still hide private methods.
    complete_in_page.call("self.render_‸", "").should_not contain("render_user_info")
    complete_in_page.call("other.other_‸", "").should_not contain("other_secret")
    complete_in_page.call("other.other_‸", "").should contain("other_public")

    # `with other yield` targets `Other`, so its private methods stay hidden.
    with_items = complete_in_page.call("Other.with_other { other_‸ }", "")
    with_items.should contain("other_public")
    with_items.should_not contain("other_secret")
  end
end
