require "../support/feature_client"
require "../support/prelude"

private UNSAVED_FILES = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => "require \"./extra\"\nExtra.go\n",
}

private EXTRA = "module Extra\n  def self.go; end\nend\n"

private def open_extra(c : FeatureClient, path = "src/extra.cr", text = EXTRA) : Nil
  c.notify("textDocument/didOpen", {textDocument: {uri: c.uri(path), languageId: "crystal", version: 1, text: text}})
end

describe "requires resolved through unsaved buffers" do
  it "resolves a require to an open buffer that is not on disk" do
    with_client(UNSAVED_FILES) do |c|
      File.exists?(File.join(c.root, "src/extra.cr")).should be_false
      c.open("src/app.cr")
      open_extra(c)
      c.locations("textDocument/definition", "src/app.cr", "Extra.go", 6).map(&.uri).should eq [c.uri("src/extra.cr")]
      c.hover("src/app.cr", "Extra.go", 6).should_not be_nil
      # The require string itself.
      c.locations("textDocument/definition", "src/app.cr", "\"./extra\"", 2).map(&.uri).should eq [c.uri("src/extra.cr")]
      c.notify("textDocument/didClose", {textDocument: {uri: c.uri("src/extra.cr")}})
      c.locations("textDocument/definition", "src/app.cr", "Extra.go", 6).should be_empty
    end
  end

  it "resolves a glob to an unsaved buffer in an existing directory" do
    files = {
      "shard.yml"      => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr"     => "require \"./parts/*\"\nPartB.x\n",
      "src/parts/a.cr" => "module PartA; end\n",
    }
    with_client(files) do |c|
      c.open("src/app.cr")
      open_extra(c, "src/parts/b.cr", "module PartB\n  def self.x; end\nend\n")
      c.locations("textDocument/definition", "src/app.cr", "PartB.x", 6).map(&.uri).should eq [c.uri("src/parts/b.cr")]
    end
  end

  it "resolves when the buffer opened before the requiring file" do
    with_client(UNSAVED_FILES) do |c|
      open_extra(c)
      c.open("src/app.cr")
      c.locations("textDocument/definition", "src/app.cr", "Extra.go", 6).map(&.uri).should eq [c.uri("src/extra.cr")]
    end
  end
end
