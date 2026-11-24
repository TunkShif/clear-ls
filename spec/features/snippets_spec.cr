require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

private def do_item(src : String, **opts) : JSON::Any?
  items_at({"src/a.cr" => src}, "src/a.cr", **opts).find { |i| i["label"] == "do" && i["kind"] == 15 }
end

# The case snippet's text, with tab stops filled by integers so it
# compiles, indented the way the client does it: `in .red?\n\t$1` under a
# two-space `case` → `in .red?\n    1`.
private def case_item(src : String, **opts) : JSON::Any?
  items_at({"src/a.cr" => src}, "src/a.cr", **opts).find { |i| i["kind"] == 15 && i["label"].as_s.includes?("missing") }
end

private def fill(snippet : String, indent : String) : String
  snippet.gsub(/\$(\d+)/) { "#{$1}" }.gsub('\t', "  ").gsub('\n', "\n#{indent}")
end

# Compiles *src* with the `‸` line replaced by the item's text.
private def compiles?(src : String, snippet : String) : {Bool, String}
  path = File.tempname("clear-ls-case", ".cr")
  File.write(path, src.sub(/^([ \t]*)[a-z]*‸$/m) { |m| $1 + fill(snippet, $1) })
  buf = IO::Memory.new
  ok = Process.run(ENV["CRYSTAL"]? || "crystal", ["build", "--no-codegen", path], output: buf, error: buf).success?
  {ok, buf.to_s}
ensure
  path.try { |p| File.delete?(p) }
end

describe "block snippets" do
  files = {"src/a.cr" => "xs = [1, 2]\nh = {\"a\" => 1}\nxs.ma\nxs.sort_b\nxs.index_b\nxs.selec\nxs.each_with_ind\n[xs].each &.ma\nxs.ma { }\n"}
  snippets = {completion: {completionItem: {snippetSupport: true}}}

  it "inserts a block for block-only methods, a `name { … }` item for mixed ones", tags: "slow" do
    c = FeatureClient.new(files, text_document_caps: snippets, real_stdlib: true)
    begin
      u = c.open("src/a.cr")
      item = ->(line : Int32, ch : Int32, label : String) do
        r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: line, character: ch}})
        r["items"].as_a.find(&.["label"].==(label))
      end
      no_block_items = ->(line : Int32, ch : Int32) do
        r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: line, character: ch}})
        r["items"].as_a.none? { |i| i["label"].as_s.ends_with?("{ … }") }
      end
      m = item.call(2, 5, "map").not_nil!
      m["insertTextFormat"].should eq 2
      m["textEdit"]["newText"].should eq "map { |${1:x}| $0 }" # `yield @buffer[i]`: no usable name
      # `sort_by { |e| yield(e) }` names the parameter.
      item.call(3, 9, "sort_by").not_nil!["textEdit"]["newText"].should eq "sort_by { |${1:e}| $0 }"
      # `index_by(& : T -> U)`: one parameter; `yield elem` names it.
      item.call(4, 10, "index_by").not_nil!["textEdit"]["newText"].should eq "index_by { |${1:elem}| $0 }"
      # A non-block overload exists (`select(pattern)`, the iterator
      # `each_with_index`): the plain name, plus a `name { … }` variant.
      item.call(5, 8, "select").not_nil!["textEdit"]?.should be_nil
      item.call(6, 16, "each_with_index").not_nil!["textEdit"]?.should be_nil
      item.call(5, 8, "select { … }").not_nil!["textEdit"]["newText"].as_s.should start_with "select { |"
      item.call(6, 16, "each_with_index { … }").not_nil!["textEdit"]["newText"].as_s.should start_with "each_with_index { |"
      # `&.map` is itself a block; `xs.map { }` already has one.
      item.call(7, 14, "map").not_nil!["textEdit"]?.should be_nil
      item.call(8, 5, "map").not_nil!["textEdit"]?.should be_nil
      no_block_items.call(7, 14).should be_true
      no_block_items.call(8, 5).should be_true
    ensure
      c.cleanup
    end
  end

  it "uses do ... end with blockStyle, nothing without snippet support", tags: "slow" do
    c = FeatureClient.new(files, text_document_caps: snippets, real_stdlib: true)
    begin
      c.notify("workspace/didChangeConfiguration", {settings: {clearLs: {completion: {blockStyle: "do"}}}})
      u = c.open("src/a.cr")
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 2, character: 5}})
      r["items"].as_a.find(&.["label"].==("map")).not_nil!["textEdit"]["newText"].should eq "map do |${1:x}|\n\t$0\nend"
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 5, character: 8}})
      r["items"].as_a.find(&.["label"].==("select { … }")).not_nil!["textEdit"]["newText"].as_s.should start_with "select do |"
    ensure
      c.cleanup
    end
    c = FeatureClient.new(files, real_stdlib: true)
    begin
      u = c.open("src/a.cr")
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 2, character: 5}})
      r["items"].as_a.find(&.["label"].==("map")).not_nil!["textEdit"]?.should be_nil
    ensure
      c.cleanup
    end
  end
end

describe "block snippet rule over the stdlib" do
  it "offers `name { … }` exactly for mixed methods with a free block overload", tags: "slow" do
    c = FeatureClient.new({"src/a.cr" => "xs = [1]\nh = {1 => 2}\ns = \"a\"\nxs.\nh.\ns.\n"},
      text_document_caps: {completion: {completionItem: {snippetSupport: true}}}, real_stdlib: true)
    begin
      u = c.open("src/a.cr")
      map = c.server.index.def_map
      checked = 0
      {3 => "Array", 4 => "Hash", 5 => "String"}.each do |line, type|
        r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: line, character: line == 3 ? 3 : 2}})
        items = r["items"].as_a
        owner = map.lookup_path(type).not_nil!
        items.each do |i|
          label = i["label"].as_s
          next if label.ends_with?(" { … }") # checked from the plain item
          next unless label[0].letter?
          sites = map.lookup_member(owner, label).select(&.item.kind.def?).reject(&.item.visibility.private?)
          next if sites.empty?
          blocks = sites.select { |s| s.item.signature.try(&.params.any?(&.kind.block?)) || false }
          every = blocks.size == sites.size
          snippet = i["textEdit"]?.try(&.["newText"].as_s.includes?("{ |")) || i["textEdit"]?.try(&.["newText"].as_s.includes?("{ $0")) || false
          snippet.should eq(every), "#{type}##{label}: snippet=#{snippet}, every overload takes a block=#{every}"
          # A `name { … }` variant: the method is mixed and some block
          # overload needs no positional argument.
          free = blocks.any? { |s| s.item.signature.try(&.params.none? { |p| p.kind.positional? && p.default.nil? }) || false }
          has_variant = items.any? { |j| j["label"].as_s == "#{label} { … }" }
          has_variant.should eq(!every && free), "#{type}##{label}: variant=#{has_variant}, expected=#{!every && free}"
          checked += 1
        end
      end
      checked.should be > 150
    ensure
      c.cleanup
    end
  end
end

describe "do ... end snippet" do
  defs = <<-CR
    def each_pair(&)
      yield key, value
    end
    def walk(& : Int32, String ->)
    end
    def plain(x)
    end
    def implicit
      yield elem
    end

    CR

  it "fills block parameters from the called def" do
    i = do_item(defs + "each_pair d‸\n").not_nil!
    i["textEdit"]["newText"].should eq "do |${1:key}, ${2:value}|\n\t$0\nend"
    i["insertTextFormat"].should eq 2
    i["insertTextMode"].should eq 2
    i["detail"].should eq "do |key, value| ... end"
    # Arity from the restriction, names unknown: placeholders.
    do_item(defs + "walk do‸\n").not_nil!["textEdit"]["newText"].should eq "do |${1:x}, ${2:y}|\n\t$0\nend"
    # No block parameter, but the body yields: the compiler adds one.
    do_item(defs + "implicit d‸\n").not_nil!["textEdit"]["newText"].should eq "do |${1:elem}|\n\t$0\nend"
  end

  it "uses the stdlib's block methods", tags: "slow" do
    do_item("xs = [1, 2]\nxs.each d‸\n", real_stdlib: true).not_nil!["textEdit"]["newText"].should eq "do |${1:x}|\n\t$0\nend"
    do_item("xs = [1, 2]\nxs.each_slice(2) do‸\n", real_stdlib: true).not_nil!["textEdit"]["newText"].as_s.should start_with "do |${1:"
  end

  it "binds like the parser: `foo arg do` goes to foo" do
    do_item(defs + "each_pair plain(1) d‸\n").not_nil!["textEdit"]["newText"].as_s.should start_with "do |${1:key}"
  end

  it "offers a plain block for unknown calls, nothing for blockless defs" do
    do_item("whatever d‸\n").not_nil!["textEdit"]["newText"].should eq "do\n\t$0\nend"
    do_item(defs + "plain 1 d‸\n").should be_nil
  end

  it "is not offered off a call" do
    do_item("d‸\n").should be_nil
    do_item("x = 1 d‸\n").should be_nil
    do_item(defs + "each_pair { } d‸\n").should be_nil # already has a block
    do_item(defs + "each_pair d‸ foo\n").should be_nil
    do_item(defs + "each_pair # d‸\n").should be_nil # comment: no item at all
  end

  it "follows the setting and the client's snippet support" do
    do_item(defs + "each_pair d‸\n", settings: {completion: {doSnippet: false}}).should be_nil
    do_item(defs + "each_pair d‸\n", caps: {completion: {completionItem: {snippetSupport: false}}}).should be_nil
    # Without insertTextModeSupport: no insertTextMode.
    i = do_item(defs + "each_pair d‸\n", caps: {completion: {completionItem: {snippetSupport: true}}}).not_nil!
    i["insertTextMode"]?.should be_nil
  end

  it "keeps the keyword item" do
    labels = items_at({"src/a.cr" => defs + "each_pair d‸\n"}, "src/a.cr").select { |i| i["label"] == "do" }.map(&.["kind"].as_i)
    labels.sort.should eq [14, 15]
  end
end

describe "exhaustive case snippet" do
  types = <<-CR
    enum Color
      Red
      Green
      Blue
    end
    @[Flags]
    enum Perm
      Read
      Write
    end
    abstract class Shape; end
    class Circle < Shape; end
    abstract class Poly < Shape; end
    class Square < Poly; end
    class Cube < Square; end

    CR
  fixtures = {
    "enum"         => {"def f(x : Color)\n  case x\n  i‸\n  end\nend\np f(Color::Red)\n", "in .red?\n\t$1\nin .green?\n\t$2\nin .blue?\n\t$0"},
    "nilable enum" => {"def f(x : Color?)\n  case x\n  i‸\n  end\nend\np f(nil)\n", "in Color::Red\n\t$1\nin Color::Green\n\t$2\nin Color::Blue\n\t$3\nin nil\n\t$0"},
    "union"        => {"def f(x : Int32 | String | Nil)\n  case x\n  in‸\n  end\nend\np f(1)\n", nil},
    "bool"         => {"def f(x : Bool)\n  case x\n  i‸\n  end\nend\np f(true)\n", "in true\n\t$1\nin false\n\t$0"},
    "abstract"     => {"def f(x : Shape)\n  case x\n  i‸\n  end\nend\np f(Cube.new)\np f(Circle.new)\n", "in Circle\n\t$1\nin Square\n\t$0"},
  }

  fixtures.each do |name, (src, expected)|
    it "covers a #{name} and compiles", tags: "slow" do
      i = case_item(types + src, real_stdlib: true).not_nil!
      text = i["textEdit"]["newText"].as_s
      text.should eq expected if expected
      ok, log = compiles?(types + src, text)
      ok.should be_true, "#{name}: #{text.inspect}\n#{log}"
    end
  end

  it "lists only missing branches and keeps the typed keyword", tags: "slow" do
    i = case_item(types + "def f(x : Color)\n  case x\n  in .red?\n    1\n  i‸\n  end\nend\n", real_stdlib: true).not_nil!
    i["label"].should eq "in … (2 missing)"
    i["textEdit"]["newText"].should eq "in .green?\n\t$1\nin .blue?\n\t$0"
    i["detail"].should eq ".green?, .blue?"
    w = case_item(types + "def f(x : Bool)\n  case x\n  wh‸\n  end\nend\n", real_stdlib: true).not_nil!
    w["textEdit"]["newText"].should eq "when true\n\t$1\nwhen false\n\t$0"
  end

  it "is not offered when it can't be exhaustive or is off", tags: "slow" do
    case_item(types + "def f(x : Perm)\n  case x\n  i‸\n  end\nend\n", real_stdlib: true).should be_nil
    case_item(types + "def f(x)\n  case x\n  i‸\n  end\nend\n", real_stdlib: true).should be_nil
    case_item(types + "def f(x : Color)\n  case x\n  when .red?\n  i‸\n  end\nend\n", real_stdlib: true).should be_nil
    case_item(types + "def f(x : Color)\n  case x\n  i‸\n  end\nend\n", real_stdlib: true, settings: {completion: {caseSnippets: false}}).should be_nil
    case_item(types + "def f(x : Color)\n  y = x i‸\nend\n", real_stdlib: true).should be_nil
  end
end

describe "definition and control-flow snippets" do
  on = {completion: {definitionSnippets: true, controlFlowSnippets: true}}

  snippets = ->(src : String, settings : NamedTuple(completion: NamedTuple(definitionSnippets: Bool, controlFlowSnippets: Bool))?) do
    items_at({"src/a.cr" => src}, "src/a.cr", settings: settings).select { |i| i["kind"] == 15 }.map(&.["label"].as_s).sort
  end

  it "is off by default; the keyword stays" do
    snippets.call("cla‸\n", nil).should be_empty
    items_at({"src/a.cr" => "cla‸\n"}, "src/a.cr").any? { |i| i["label"] == "class" && i["kind"] == 14 }.should be_true
  end

  it "writes skeletons where the compiler accepts them" do
    i = items_at({"src/a.cr" => "cla‸\n"}, "src/a.cr", settings: on).find { |x| x["kind"] == 15 && x["label"] == "class" }.not_nil!
    i["textEdit"]["newText"].should eq "class ${1:Name}\n\t$0\nend"
    i["insertTextMode"].should eq 2
    i["detail"].should eq "class Name … end"
    snippets.call("class A\n  de‸\nend\n", on).should eq ["def"]
    snippets.call("enum E\n  A\n  m‸\nend\n", on).should eq ["macro"] # no `module` in an enum
    # Inside a def: control flow only.
    snippets.call("def f\n  c‸\nend\n", on).should eq ["case"]
    snippets.call("def f\n  i‸\nend\n", on).should eq ["if"]
    # Inside `if` outside a def: no definitions ("can't declare ... dynamically").
    snippets.call("if x\n  cla‸\nend\n", on).should be_empty
    snippets.call("if x\n  wh‸\nend\n", on).should eq ["while"]
  end

  it "is never offered off a statement start" do
    snippets.call("x if i‸\n", on).should be_empty
    snippets.call("x = i‸\n", on).should be_empty
    snippets.call("foo(i‸)\n", on).should be_empty
    snippets.call("return i‸\n", on).should be_empty
  end

  it "skips structural snippets in an enum body, also for control flow" do
    snippets.call("enum E\n  A\n  i‸\nend\n", on).should be_empty
  end
end
