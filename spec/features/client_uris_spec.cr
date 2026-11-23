require "../support/feature_client"
require "../support/prelude"

# The unnamed-buffer snippet of the issue (`file://`, Neovim).
private UNNAMED = <<-CR
  class Foo
    property name = "hello"
  end

  foo = Foo.new
  foo.name
  CR

private URI_FILES = {
  "shard.yml" => "name: app\ntargets:\n  app:\n    main: src/a.cr\n",
  "src/a.cr"  => "require \"./b\"\nclass Foo\n  def name; end\nend\nf = Foo.new\nf.name\nDep.go\n",
  "src/b.cr"  => "module Dep\n  def self.go; end\nend\n",
}

describe "client URI spellings" do
  it "answers a pathless open document under its own URI" do
    with_client({"src/main.cr" => ""}) do |c|
      c.notify("textDocument/didOpen", {textDocument: {uri: "file://", languageId: "crystal", version: 1, text: UNNAMED}})
      r = c.request("textDocument/definition", {textDocument: {uri: "file://"}, position: {line: 5, character: 4}})
      locs = r.as_a
      locs.size.should eq 1
      locs.first["uri"].as_s.should eq "file://"
      locs.first["range"]["start"]["line"].as_i.should eq 1

      symbols = c.request("workspace/symbol", {query: "name"}).as_a
      symbols.select { |s| s["location"]["uri"].as_s == "file://" }.should_not be_empty
      symbols.none? { |s| s["location"]["uri"].as_s == "file:///" }.should be_true
    end
  end

  it "answers an open document under the client's spelling and closed ones canonically" do
    with_client(URI_FILES) do |c|
      doc = "file://#{URI.encode_path(c.root)}//src/a.cr"
      c.notify("textDocument/didOpen", {textDocument: {uri: doc, languageId: "crystal", version: 1, text: File.read(File.join(c.root, "src/a.cr"))}})
      # In-file definition names the buffer as the client opened it.
      c.locations_at("textDocument/definition", doc, c.pos("src/a.cr", "f.name", 2)).map(&.uri).should eq [doc]
      # A file that is not open keeps its canonical name.
      c.locations_at("textDocument/definition", doc, c.pos("src/a.cr", "Dep.go", 4)).map(&.uri).should eq [c.uri("src/b.cr")]
    end
  end
end
