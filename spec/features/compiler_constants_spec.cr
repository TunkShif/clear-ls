require "../support/feature_client"
require "../support/prelude"

# Phase 22 step 4: constants the compiler defines with no source.
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    a = ARGV
    c = ARGC_UNSAFE
    v = Crystal::VERSION
    f = Crystal::ALL_FLAGS
    module Crystal
      X = VERSION
    end
    Crystal::
    nil
    CR
}

describe "compiler-defined constants" do
  it "have a type, a hover and completion; ARGV is typed through them", tags: "slow" do
    c = FeatureClient.new(APP, real_stdlib: true)
    begin
      u = c.open("src/app.cr")
      c.hover!("src/app.cr", "a = ").should contain "a : Array(String)\n"
      c.hover!("src/app.cr", "ARGV").should start_with "```crystal\nARGV : Array(String)\n```"
      c.hover!("src/app.cr", "c = ").should contain "c : Int32\n"
      c.hover!("src/app.cr", "f = ").should contain "f : Array(String)\n"
      ver = c.hover!("src/app.cr", "VERSION\n")
      ver.should start_with "```crystal\nCrystal::VERSION : String\n```\n\nThe version of the Crystal compiler."
      ver.should contain "Defined by the compiler"
      # Unqualified inside `module Crystal`.
      c.hover!("src/app.cr", "VERSION\nend").should start_with "```crystal\nCrystal::VERSION : String"
      c.hover!("src/app.cr", "ARGC_UNSAFE").should start_with "```crystal\nARGC_UNSAFE : Int32"
      # No source: no definition.
      c.locations("textDocument/definition", "src/app.cr", "ARGC_UNSAFE").should be_empty
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: c.pos("src/app.cr", "Crystal::\nnil", 9)})
      labels = r["items"].as_a.map(&.["label"].as_s)
      labels.should contain "VERSION"
      labels.should contain "TARGET_TRIPLE"
    ensure
      c.try(&.cleanup)
    end
  end

  it "give way to a source declaration of the same name" do
    files = {
      "shard.yml"  => APP["shard.yml"],
      "src/app.cr" => "module Crystal\n  VERSION = 1\nend\nv = Crystal::VERSION\nCrystal::\nnil\n",
    }
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      c.hover!("src/app.cr", "v = ").should contain "v : Int32\n"
      c.hover!("src/app.cr", "VERSION\n").should start_with "```crystal\nCrystal::VERSION : Int32\n```\n\n= `1`"
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: c.pos("src/app.cr", "Crystal::\nnil", 9)})
      r["items"].as_a.select(&.["label"].== "VERSION").map(&.["detail"].as_s).should eq ["= 1"]
    end
  end
end
