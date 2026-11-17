require "../support/feature_client"
require "../support/prelude"

# Phase 22 step 3: constant hover shows the type, then the value text,
# then the doc.
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    module App
      # Default greeting.
      GREETING = "hi"
      private LIMIT = 10
      TABLE = {
        "a" => 1,
      }
      LONG = "#{"x" * 90}"
      enum Color
        Red
        Green = 5
      end
      WHAT = some_unknown_call
    end

    g = App::GREETING
    c = App::Color::Green
    w = App::WHAT
    CR
}

describe "constant hover" do
  it "shows the type first, the value and the doc" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      # Reference (cursor on the constant's segment) and declaration.
      ref = c.hover!("src/app.cr", "GREETING\n")
      ref.should eq "```crystal\nApp::GREETING : String\n```\n\n= `\"hi\"`\n\nDefault greeting."
      c.hover!("src/app.cr", "GREETING =").should eq ref
      c.hover!("src/app.cr", "LIMIT").should start_with "```crystal\nprivate App::LIMIT : Int32\n```"
      # A multi-line value: its first line and `…`.
      c.hover!("src/app.cr", "TABLE").should contain "App::TABLE : Hash(String, Int32)\n```\n\n= `{ …`"
      # A long value is cut at 80 chars.
      long = c.hover!("src/app.cr", "LONG")
      long.should contain "= `\"#{"x" * 79} …`"
    end
  end

  it "gives enum members their enum type, and falls back to the value without a type" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "Red").should start_with "```crystal\nApp::Color::Red : App::Color\n```"
      c.hover!("src/app.cr", "Green\n").should start_with "```crystal\nApp::Color::Green : App::Color\n```\n\n= `5`"
      c.hover!("src/app.cr", "WHAT =").should start_with "```crystal\nApp::WHAT = some_unknown_call\n```"
    end
  end
end
