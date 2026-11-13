require "./support/feature_client"
require "./support/prelude"

# Fix round: the return type hint of `def foo()` goes after `)`.
# Empty parens produce no `param_list` node, only `(` `)` tokens.

describe "return type hint after empty parens" do
  src = <<-CR
    def foo()
    end

    def self.bar( )
      1
    end

    def baz
      "s"
    end

    def qux(x : Int32)
      x
    end
    CR

  it "anchors after `)` with or without params, after the name without parens" do
    with_client({"src/a.cr" => src}, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 20, character: 0}}})
      lines = src.lines
      got = hints.as_a.select { |h| h["label"].as_s.starts_with?(" : ") }.map do |h|
        l = h["position"]["line"].as_i
        ch = h["position"]["character"].as_i
        "#{lines[l][0, ch]}#{h["label"].as_s}|#{lines[l][ch..]}"
      end
      got.should eq [
        "def foo() : Nil|",
        "def self.bar( ) : Int32|",
        "def baz : String|",
        "def qux(x : Int32) : Int32|",
      ]
    end
  end
end
