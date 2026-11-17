require "../support/feature_client"
require "../support/prelude"

# Phase 21: plain `{% if %}` branches are code for IDE features.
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
