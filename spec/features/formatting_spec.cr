require "../support/feature_client"
require "../support/prelude"

private UNFORMATTED = <<-CR
  class Foo
    def a
      x   =   1
      y = {a:   1,
        bcd: 2}
      x+y.size
    end

    def b( x )
      x+1
    end
  end

  CR

private def range_format(c : FeatureClient, u : String, first : Int32, last : Int32, last_col = 1)
  c.request("textDocument/rangeFormatting", {textDocument: {uri: u}, range: {start: {line: first, character: 0}, end: {line: last, character: last_col}}, options: {tabSize: 2, insertSpaces: true}})
end

describe "formatting" do
  it "formats the buffer (unsaved text) with crystal tool format" do
    with_client({"a.cr" => "def foo\n  1\nend\n"}) do |c|
      u = c.open("a.cr")
      c.notify("textDocument/didChange", {textDocument:   {uri: u, version: 2},
                                          contentChanges: [{text: "def foo\n  1\nend\n\ndef bar( x )\n x+1\nend\n"}]})
      edits = c.request("textDocument/formatting", {textDocument: {uri: u}, options: {tabSize: 2, insertSpaces: true}}).as_a
      edits.size.should eq 1
      edits[0]["range"].should eq JSON.parse(%({"start":{"line":4,"character":0},"end":{"line":6,"character":0}}))
      edits[0]["newText"].should eq "def bar(x)\n  x + 1\n"
    end
  end

  it "returns null on a syntax error" do
    with_client({"a.cr" => "def foo(\n"}) do |c|
      u = c.open("a.cr")
      c.request("textDocument/formatting", {textDocument: {uri: u}, options: {tabSize: 2, insertSpaces: true}}).raw.should be_nil
      c.notifications("window/logMessage").last["message"].as_s.should contain "syntax error"
    end
  end
end

describe "range formatting" do
  it "advertises rangeFormatting" do
    with_client({"a.cr" => "x = 1\n"}) do |c|
      c.init_result["capabilities"]["documentRangeFormattingProvider"].should eq true
    end
  end

  it "formats only the hunks of the selected lines, with the file's indentation" do
    with_client({"a.cr" => UNFORMATTED}) do |c|
      u = c.open("a.cr")
      edits = range_format(c, u, 2, 2).as_a
      edits.size.should eq 1
      edits[0]["range"].should eq JSON.parse(%({"start":{"line":2,"character":0},"end":{"line":3,"character":0}}))
      edits[0]["newText"].should eq "    x = 1\n"
      # The hash continuation is aligned against its first line.
      range_format(c, u, 4, 5).as_a.map(&.["newText"].as_s).should eq ["         bcd: 2}\n    x + y.size\n"]
      edits = range_format(c, u, 9, 9).as_a
      edits.map(&.["newText"].as_s).should eq ["  def b(x)\n    x + 1\n"]
    end
  end

  it "gives no edits for an already formatted range" do
    with_client({"a.cr" => "def a\n  1\nend\n\ndef b( x )\n  x\nend\n"}) do |c|
      u = c.open("a.cr")
      range_format(c, u, 0, 2).as_a.should be_empty
      range_format(c, u, 4, 4).as_a.size.should eq 1
    end
  end

  it "does not take the line a range ends at column 0" do
    with_client({"a.cr" => "x  =  1\nz\ny  =  2\n"}) do |c|
      u = c.open("a.cr")
      range_format(c, u, 0, 2, 0).as_a.map(&.["newText"].as_s).should eq ["x = 1\n"]
    end
  end

  it "returns null on a syntax error anywhere" do
    with_client({"a.cr" => "x  =  1\ndef foo(\n"}) do |c|
      u = c.open("a.cr")
      range_format(c, u, 0, 0).raw.should be_nil
      c.notifications("window/logMessage").last["message"].as_s.should contain "syntax error"
    end
  end
end
