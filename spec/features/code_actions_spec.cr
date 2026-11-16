require "../support/feature_client"
require "../support/prelude"

describe "code actions" do
  it "applies the compiler's suggestion and adds missing requires" do
    files = {
      "shard.yml"        => "name: ca\ntargets:\n  ca:\n    main: src/app.cr\n",
      "src/app.cr"       => "require \"./util\"\nw = Widget.new\nw.rendr\n",
      "src/util.cr"      => "",
      "src/ui/widget.cr" => "class Widget\n  def render; end\nend\n",
    }
    with_client(files) do |c|
      u = c.open("src/app.cr")
      typo = {range: {start: {line: 2, character: 2}, end: {line: 2, character: 7}}, severity: 1, source: "crystal",
              message: "undefined method 'rendr' for Widget\nDid you mean 'render'?"}
      missing = {range: {start: {line: 1, character: 4}, end: {line: 1, character: 10}}, severity: 1, source: "crystal",
                 message: "undefined constant Widget"}
      acts = c.request("textDocument/codeAction", {textDocument: {uri: u}, range: typo[:range], context: {diagnostics: [typo, missing]}}).as_a
      acts.map(&.["title"].as_s).should eq ["Replace with 'render'", %(Add require "./ui/widget")]
      acts[0]["edit"]["changes"][u][0]["newText"].should eq "render"
      edit = acts[1]["edit"]["changes"][u][0]
      edit["newText"].should eq %(require "./ui/widget"\n)
      edit["range"]["start"]["line"].should eq 1 # after `require "./util"`
      # Not from other sources.
      acts = c.request("textDocument/codeAction", {textDocument: {uri: u}, range: typo[:range], context: {diagnostics: [typo.merge({source: "ameba"})]}}).as_a
      acts.should be_empty
    end
  end
end

describe "block form code action" do
  it "offers the conversion, and a disabled action with the reason" do
    c = FeatureClient.new({"src/a.cr" => "def go(xs)\n  xs.each { |x| puts x }\n  foo bar { 1 }\nend\n"})
    begin
      u = c.open("src/a.cr")
      act = ->(line : Int32, ch : Int32, only : Array(String)?) do
        ctx = only ? {diagnostics: [] of String, only: only} : {diagnostics: [] of String}
        c.request("textDocument/codeAction", {textDocument: {uri: u}, range: {start: {line: line, character: ch}, end: {line: line, character: ch}}, context: ctx}).as_a
      end
      a = act.call(1, 18, nil).find(&.["kind"].==("refactor.rewrite")).not_nil!
      a["title"].should eq "Convert to do ... end"
      a["edit"]["changes"][u][0]["newText"].should eq "do |x|\n    puts x\n  end"
      d = act.call(2, 12, ["refactor"]).first
      d["disabled"]["reason"].as_s.should contain "`foo`"
      act.call(1, 18, ["quickfix"]).should be_empty
    ensure
      c.cleanup
    end
  end
end
