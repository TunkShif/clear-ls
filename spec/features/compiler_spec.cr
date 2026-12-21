require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

describe "compiler diagnostics" do
  it "publishes errors of shard targets at startup, with codepoint columns", tags: "slow" do
    with_client({
      "shard.yml"   => "name: x\ntargets:\n  x:\n    main: src/x.cr\n",
      "src/x.cr"    => "require \"./util\"\nputs twice(2)\n",
      "src/util.cr" => "def twice(n)\n  s = \"😀\"; n.nope\nend\n",
    }, compiler: COMPILER_ON) do |c|
      c.wait_compiler
      diags = c.diagnostics("src/util.cr").not_nil!
      diags.size.should eq 1
      d = diags.first
      d["message"].should eq "undefined method 'nope' for Int32"
      d["severity"].should eq 1
      d["source"].should eq "crystal"
      # `  s = "😀"; n.nope`: compiler column 14 (codepoints, 1-based) is
      # utf-16 character 14 (the emoji is two units).
      d["range"].should eq JSON.parse(%({"start":{"line":1,"character":14},"end":{"line":1,"character":18}}))
      d["relatedInformation"][0]["message"].as_s.should contain "instantiating 'twice(Int32)'"
      d["relatedInformation"][0]["location"]["uri"].should eq c.uri("src/x.cr")
    end
  end

  it "clears diagnostics after a fixing save", tags: "slow" do
    with_client({
      "shard.yml" => "name: x\ntargets:\n  x:\n    main: src/x.cr\n",
      "src/x.cr"  => "1.nope\n",
    }, compiler: COMPILER_ON) do |c|
      c.wait_compiler
      c.diagnostics("src/x.cr").not_nil!.size.should eq 1
      File.write(File.join(c.root, "src/x.cr"), "puts 1\n")
      c.notify("textDocument/didSave", {textDocument: {uri: c.uri("src/x.cr")}})
      c.wait_compiler
      c.diagnostics("src/x.cr").should eq [] of JSON::Any
    end
  end

  it "checks a file outside every target on open, warnings included", tags: "slow" do
    with_client({
      "scripts/s.cr" => "@[Deprecated(\"no\")]\ndef old; end\nold\n",
    }, compiler: COMPILER_ON) do |c|
      c.wait_compiler
      c.diagnostics("scripts/s.cr").should be_nil
      c.open("scripts/s.cr")
      c.wait_compiler
      d = c.diagnostics("scripts/s.cr").not_nil!.first
      d["severity"].should eq 2
      d["message"].should eq "Deprecated ::old. no"
      d["range"]["start"].should eq JSON.parse(%({"line":2,"character":0}))
    end
  end

  it "reports stdlib errors at the workspace call", tags: "slow" do
    with_client({"a.cr" => "[1, 2].sum(\"a\")\n"}, compiler: COMPILER_ON) do |c|
      c.open("a.cr")
      c.wait_compiler
      d = c.diagnostics("a.cr").not_nil!.first
      d["message"].as_s.should start_with "expected argument #1 to 'String#+'"
      d["range"]["start"].should eq JSON.parse(%({"line":0,"character":7}))
      d["relatedInformation"].as_a.last["location"]["uri"].as_s.should end_with "enumerable.cr"
    end
  end

  it "republishes known problems when a checked file is reopened", tags: "slow" do
    with_client({
      "shard.yml" => "name: x\ntargets:\n  x:\n    main: src/x.cr\n",
      "src/x.cr"  => "1.nope\n",
    }, compiler: COMPILER_ON) do |c|
      c.wait_compiler
      count = -> { c.notifications("textDocument/publishDiagnostics").count { |n| n["uri"] == c.uri("src/x.cr") } }
      count.call.should eq 1
      # Neovim's `:e`: the client drops the diagnostics on didClose.
      u = c.open("src/x.cr")
      c.notify("textDocument/didClose", {textDocument: {uri: u}})
      c.open("src/x.cr")
      c.wait_compiler
      count.call.should eq 3
      c.diagnostics("src/x.cr").not_nil!.size.should eq 1
    end
  end

  it "stays quiet when disabled" do
    with_client({"a.cr" => "1.nope\n"}) do |c|
      c.open("a.cr")
      c.server.checker.should be_nil
      c.notifications("textDocument/publishDiagnostics").should be_empty
    end
  end

  it "checks conventional library shard src/<name>.cr at startup without warning", tags: "slow" do
    with_client({
      "shard.yml"          => "name: my-lib\nversion: 0.1.0\n",
      "src/my-lib.cr"      => "require \"./my_lib/util\"\nMyLib.run\n",
      "src/my_lib/util.cr" => "module MyLib\n  def self.run\n    1.nope\n  end\nend\n",
    }, compiler: COMPILER_ON) do |c|
      c.wait_compiler
      c.notifications("window/showMessage").should be_empty
      diags = c.diagnostics("src/my_lib/util.cr").not_nil!
      diags.size.should eq 1
      diags.first["message"].should eq "undefined method 'nope' for Int32"
    end
  end
end

describe "entry target resolution and warnings" do
  it "warns once when a shard.yml project has no targets and no conventional src/<name>.cr" do
    with_client({
      "shard.yml"  => "name: my_app\nversion: 0.1.0\n",
      "src/app.cr" => "class App; end\n",
    }) do |c|
      msgs = c.notifications("window/showMessage")
      msgs.size.should eq 1
      msgs[0]["type"].as_i.should eq 2
      text = msgs[0]["message"].as_s
      text.should contain "src/my_app.cr"
      text.should contain "single-file mode"
      text.should contain "targets"
      text.should contain "compiler.entries"
    end
  end

  it "warns when shard.yml targets.*.main points to missing files" do
    with_client({
      "shard.yml"     => "name: my_app\ntargets:\n  app:\n    main: src/missing.cr\n",
      "src/my_app.cr" => "class App; end\n",
    }) do |c|
      msgs = c.notifications("window/showMessage")
      msgs.size.should eq 1
      msgs[0]["type"].as_i.should eq 2
      text = msgs[0]["message"].as_s
      text.should contain "targets.*.main"
      text.should contain "src/missing.cr"
      text.should contain "single-file mode"
    end
  end

  it "warns about missing targets even when another target exists" do
    with_client({
      "shard.yml"  => "name: my_app\ntargets:\n  app:\n    main: src/app.cr\n  gone:\n    main: src/gone.cr\n",
      "src/app.cr" => "class App; end\n",
    }) do |c|
      msgs = c.notifications("window/showMessage")
      msgs.size.should eq 1
      msgs[0]["type"].as_i.should eq 2
      text = msgs[0]["message"].as_s
      text.should contain "src/gone.cr"
      text.should contain "using src/app.cr"
    end
  end

  it "warns when compiler.entries points to missing files" do
    with_client({
      "shard.yml"  => "name: my_app\nversion: 0.1.0\n",
      "src/app.cr" => "class App; end\n",
    }, compiler: {enabled: false, entries: ["src/missing.cr"]}) do |c|
      msgs = c.notifications("window/showMessage")
      msgs.size.should eq 1
      msgs[0]["type"].as_i.should eq 2
      text = msgs[0]["message"].as_s
      text.should contain "compiler.entries"
      text.should contain "src/missing.cr"
    end
  end

  it "stays silent for valid targets, conventional src/<name>.cr, valid compiler.entries, and loose files" do
    with_client({
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => "class App; end\n",
    }) do |c|
      c.notifications("window/showMessage").should be_empty
    end

    with_client({
      "shard.yml"     => "name: my-lib\nversion: 0.1.0\n",
      "src/my-lib.cr" => "module MyLib; end\n",
    }) do |c|
      c.notifications("window/showMessage").should be_empty
    end

    with_client({
      "shard.yml" => "name: crystal-pg\nversion: 0.1.0\n",
      "src/pg.cr" => "module PG; end\n",
    }, compiler: {enabled: false, entries: ["src/pg.cr"]}) do |c|
      c.notifications("window/showMessage").should be_empty
    end

    with_client({"scratch.cr" => "puts 1\n"}) do |c|
      c.notifications("window/showMessage").should be_empty
    end
  end
end

describe "clearLs/expandMacro" do
  files = {
    "shard.yml"    => "name: x\ntargets:\n  x:\n    main: src/x.cr\n",
    "src/x.cr"     => "require \"./model\"\nputs Model.new.size\n",
    "src/model.cr" => "macro twice(name)\n  def {{name.id}}; 2; end\nend\n\nclass Model\n  x = \"😀\"; getter size : Int32 = 1\n  twice width\nend\n",
  }

  it "expands a macro call in a required file", tags: "slow" do
    with_client(files) do |c|
      u = c.open("src/model.cr")
      # On `getter`, after the emoji (utf-16 column 12).
      r = c.request("clearLs/expandMacro", {textDocument: {uri: u}, position: c.pos("src/model.cr", "getter", 2)})
      r["status"].should eq "ok"
      e = r["expansions"][0]
      e["original"].should eq "getter(size : Int32 = 1)"
      e["steps"][0]["source"].as_s.should contain "def size : Int32"
      m = e["steps"][0]["macros"][0]
      m["name"].should eq "getter"
      m["location"]["uri"].as_s.should end_with "object/properties.cr"

      r = c.request("clearLs/expandMacro", {textDocument: {uri: u}, position: c.pos("src/model.cr", "twice width")})
      r["expansions"][0]["steps"][0]["source"].as_s.should contain "def width"
      r["expansions"][0]["steps"][0]["macros"][0]["location"]["uri"].should eq u
    end
  end

  it "fails softly outside macros and refuses unsaved buffers", tags: "slow" do
    with_client(files) do |c|
      u = c.open("src/model.cr")
      r = c.request("clearLs/expandMacro", {textDocument: {uri: u}, position: {line: 0, character: 1}})
      r["status"].should eq "failed"
      c.notify("textDocument/didChange", {textDocument: {uri: u, version: 2}, contentChanges: [{text: "# changed\n"}]})
      expect_raises(Exception, /save the file first/) do
        c.request("clearLs/expandMacro", {textDocument: {uri: u}, position: {line: 0, character: 1}})
      end
    end
  end
end
