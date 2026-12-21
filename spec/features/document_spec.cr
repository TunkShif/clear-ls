require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

describe "server capabilities" do
  it "indexes the workspace" do
    with_client(APP) do |c|
      c.server.index.size.should eq 3
    end
  end
end

describe "document and workspace symbols" do
  it "returns nested document symbols" do
    with_client(APP) do |c|
      syms = c.request("textDocument/documentSymbol", {textDocument: {uri: c.uri("src/models/user.cr")}})
      mod = syms[0]
      mod["name"].should eq "App::Models"
      user = mod["children"][0]
      user["name"].should eq "User"
      user["kind"].should eq 5
      user["children"].as_a.map(&.["name"].as_s).should eq ["ROLE", "name", "initialize"]
      user["selectionRange"]["start"].should eq JSON.parse(%({"line":2,"character":8}))
    end
  end

  it "finds workspace symbols, project files first" do
    with_client(APP) do |c|
      res = c.request("workspace/symbol", {query: "base"})
      res.as_a.map(&.["name"].as_s).should eq ["Base"]
      res[0]["containerName"].should eq "Dep"
      user = c.request("workspace/symbol", {query: "User"}).as_a.find! { |s| s["name"] == "User" }
      user["containerName"].should eq "App::Models"
      res[0]["location"]["uri"].should eq c.uri("lib/dep/src/dep.cr")
      c.request("workspace/symbol", {query: "usr"}).as_a.map(&.["name"].as_s).should contain("User")
    end
  end
end

describe "folding and selection ranges" do
  it "folds blocks and comment runs and nests selection ranges" do
    with_client(APP) do |c|
      u = c.open("src/app.cr")
      folds = c.request("textDocument/foldingRange", {textDocument: {uri: u}}).as_a
      folds.map { |f| {f["startLine"].as_i, f["endLine"].as_i} }.should contain({4, 13})
      sel = c.request("textDocument/selectionRange", {textDocument: {uri: u}, positions: [c.pos("src/app.cr", "ROLE")]})
      depth = 0
      node = sel[0]
      while node
        depth += 1
        node = node["parent"]?
      end
      depth.should be > 4
    end
  end
end

describe "semantic tokens" do
  it "returns semantic tokens for params, locals, ivars, types, and methods" do
    with_client(LOCALS_APP) do |c|
      u = c.open("src/app.cr")
      types = IDE::TokenType.names.map(&.camelcase(lower: true))
      toks = decode_tokens(c.request("textDocument/semanticTokens/full", {textDocument: {uri: u}})["data"].as_a)
      text = File.read(File.join(c.root, "src/app.cr")).lines
      named = toks.map { |(l, col, len, t, m)| {text[l][col, len], types[t], m & 1 == 1} }
      named.should contain({"App", "namespace", true})
      named.should contain({"Greeter", "class", true})
      named.should contain({"greet", "method", true})
      named.should contain({"@name", "property", false})
      named.should contain({"times", "parameter", true})
      named.should contain({"message", "variable", true})
      named.should contain({"i", "parameter", false})
      named.should contain({"String", "type", false})
      # Positions are increasing.
      toks.map { |t| {t[0], t[1]} }.should eq toks.map { |t| {t[0], t[1]} }.sort
    end
  end

  it "emits semantic tokens inside heredoc interpolations" do
    files = {"src/app.cr" => <<-'CR'}
      class Box
        LABEL = "ok"

        def initialize(@tag : String)
        end

        def show(n : Int32)
          <<-TEXT
            #{LABEL}: #{@tag} (#{n})
            TEXT
        end
      end
      CR
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      types = IDE::TokenType.names.map(&.camelcase(lower: true))
      toks = decode_tokens(c.request("textDocument/semanticTokens/full", {textDocument: {uri: u}})["data"].as_a)
      text = File.read(File.join(c.root, "src/app.cr")).lines
      named = toks.map { |(l, col, len, t, m)| {l + 1, text[l][col, len], types[t], m & 1 == 1} }
      named.should contain({9, "LABEL", "variable", false})
      named.should contain({9, "@tag", "property", false})
      named.should contain({9, "n", "parameter", false})
    end
  end
end

describe "answers after edits" do
  it "keeps answers current after edits" do
    with_client(APP) do |c|
      u = c.open("src/models/user.cr")
      c.notify("textDocument/didChange", {
        textDocument:   {uri: u, version: 2},
        contentChanges: [{range: {start: {line: 2, character: 8}, end: {line: 2, character: 12}}, text: "Account"}],
      })
      c.server.index.def_map.lookup_path("App::Models::Account").should_not be_nil
      c.server.index.def_map.lookup_path("App::Models::User").should be_nil
      c.notify("textDocument/didClose", {textDocument: {uri: u}})
      c.server.index.def_map.lookup_path("App::Models::User").should_not be_nil
    end
  end
end

describe "positions after body edits" do
  it "keeps definition, hover and implementation on moved declarations" do
    src = "class A\n  def bar\n    1\n  end\n\n  def foo : Int32\n    1\n  end\nend\n\nclass B < A\n  def foo : Int32\n    2\n  end\nend\nA.new.foo\n"
    with_client({"src/a.cr" => src}, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      c.request("textDocument/definition", {textDocument: {uri: u}, position: {line: 15, character: 7}})
      rebuilds = c.server.index.rebuilds
      # Body-only edit in `bar`: two lines more, declarations unchanged.
      c.notify("textDocument/didChange", {textDocument:   {uri: u, version: 2},
                                          contentChanges: [{range: {start: {line: 2, character: 0}, end: {line: 2, character: 0}}, text: "    x = 1\n    y = 2\n"}]})
      d = c.request("textDocument/definition", {textDocument: {uri: u}, position: {line: 17, character: 7}})
      d[0]["range"]["start"].should eq JSON.parse(%({"line":7,"character":6}))
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: {line: 7, character: 7}})
      h["contents"]["value"].as_s.should contain("def A#foo() : Int32")
      impl = c.request("textDocument/implementation", {textDocument: {uri: u}, position: {line: 7, character: 7}})
      impl.as_a.map(&.["range"]["start"]["line"].as_i).should eq [13]
      c.server.index.rebuilds.should eq rebuilds
    end
  end
end
