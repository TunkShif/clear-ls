require "../support/feature_client"
require "../support/prelude"

# Plain `{% if %}` branches are code for IDE features, not macro-only.
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    class Greeter
      def name : String
        "g"
      end

      {% if flag?(:linux) %}
        def shout
          loud = name.upcase
          loud.size
        end
      {% end %}

      {% if flag?(:win32) %}
        def whisper
          quiet = name
          quiet.size
        end
      {% end %}
    end
    CR
}

describe "plain {% if %} branches at declaration level" do
  it "hover, definition and completion inside a def of an active branch" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "loud = ").should contain "loud : String"
      c.hover!("src/app.cr", "upcase").should contain "String#upcase"
      c.locations("textDocument/definition", "src/app.cr", "name.upcase").map { |l| {l.path, l.line} }.should eq [{"src/app.cr", 2}]
      # The local's other reference is in the same body.
      c.locations("textDocument/references", "src/app.cr", "loud.size", include_declaration: true).map(&.line).should eq [8, 9]
      labels = c.completion_items("src/app.cr", c.pos("src/app.cr", "loud.size", 5)).map(&.["label"].as_s)
      labels.should contain "size"
    end
  end

  it "the same inside a def of a branch that is inactive on this target" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "quiet = ").should contain "quiet : String"
      c.hover!("src/app.cr", "quiet.size", 6).should contain "String#size"
      c.locations("textDocument/definition", "src/app.cr", "name\n").map { |l| {l.path, l.line} }.should eq [{"src/app.cr", 2}]
    end
  end
end

private BODY_APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    lib LibX
      fun free(p : Int32, n : Int32) : Nil
    end

    class Buf
      def release(ptr : Int32)
        {% if flag?(:linux) %}
          name = "buf".upcase
          LibX.free(ptr, name.size)
        {% else %}
          other = "w"
          other.size
        {% end %}
        name
      end

      {% if flag?(:linux) %}
        def shout
        end
      {% end %}
    end

    {% if flag?(:linux) %}
      require "./other"
    {% end %}
    CR
  "src/other.cr" => "# other\n",
}

private def decode_tokens(data : Array(JSON::Any)) : Array({Int32, Int32, Int32, Int32, Int32})
  line = col = 0
  data.map(&.as_i).each_slice(5).map do |(dl, dc, len, t, m)|
    line += dl
    col = dl == 0 ? col + dc : dc
    {line, col, len, t, m}
  end.to_a
end

describe "plain {% if %} branches in method bodies" do
  it "hover, definition and completion" do
    with_client(BODY_APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "name = ").should contain "name : String"
      c.hover!("src/app.cr", "upcase").should contain "String#upcase"
      c.hover!("src/app.cr", "free(ptr").should contain "LibX.free"
      c.hover!("src/app.cr", "other = ").should contain "other : String"
      c.locations("textDocument/definition", "src/app.cr", "free(ptr").map(&.line).should eq [2]
      labels = c.completion_items("src/app.cr", c.pos("src/app.cr", "name.size", 5)).map(&.["label"].as_s)
      labels.should contain "size"
    end
  end

  it "references, rename and highlight of a local, also after the {% end %}" do
    with_client(BODY_APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      c.locations("textDocument/references", "src/app.cr", "name = ", include_declaration: true).map(&.line).should eq [8, 9, 14]
      r = c.request("textDocument/rename", {textDocument: {uri: u}, position: c.pos("src/app.cr", "name = "), newName: "title"})
      r["changes"][u].as_a.map { |e| e["range"]["start"]["line"].as_i + 1 }.sort.should eq [8, 9, 14]
      hl = c.request("textDocument/documentHighlight", {textDocument: {uri: u}, position: c.pos("src/app.cr", "name = ")})
      hl.as_a.map { |h| h["range"]["start"]["line"].as_i + 1 }.should eq [8, 9, 14]
      # Workspace references of the fun and of the lib find the call in
      # the branch.
      c.locations("textDocument/references", "src/app.cr", "free(p :", include_declaration: false).map(&.line).should eq [9]
      c.locations("textDocument/references", "src/app.cr", "LibX\n", include_declaration: false).map(&.line).should eq [9]
      links = c.request("textDocument/documentLink", {textDocument: {uri: u}}).as_a
      links.map { |l| {l["range"]["start"]["line"].as_i + 1, l["target"].as_s.ends_with?("src/other.cr")} }.should eq [{24, true}]
    end
  end

  it "signature help, inlay hints, semantic tokens and document symbols" do
    with_client(BODY_APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      sig = c.request("textDocument/signatureHelp", {textDocument: {uri: u}, position: c.pos("src/app.cr", "name.size)")})
      sig["signatures"][0]["label"].as_s.should contain "free(p : Int32, n : Int32)"
      sig["activeParameter"].as_i.should eq 1
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 30, character: 0}}})
      hints.as_a.map { |h| {h["position"]["line"].as_i + 1, h["label"].as_s} }.should contain({8, ": String"})
      types = IDE::TokenType.names.map(&.camelcase(lower: true))
      text = File.read(File.join(c.root, "src/app.cr")).lines
      toks = decode_tokens(c.request("textDocument/semanticTokens/full", {textDocument: {uri: u}})["data"].as_a)
      named = toks.map { |(l, col, len, t, m)| {l + 1, text[l][col, len], types[t]} }
      named.should contain({8, "name", "variable"})
      named.should contain({9, "ptr", "parameter"})
      named.should contain({9, "LibX", "namespace"})
      named.should contain({18, "shout", "method"})
      toks.map { |t| {t[0], t[1]} }.should eq toks.map { |t| {t[0], t[1]} }.sort
      syms = c.request("textDocument/documentSymbol", {textDocument: {uri: u}})
      buf = syms.as_a.find! { |s| s["name"] == "Buf" }
      buf["children"].as_a.map(&.["name"].as_s).should eq ["release", "shout"]
    end
  end
end
