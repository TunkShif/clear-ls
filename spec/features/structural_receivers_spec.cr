require "../support/feature_client"

private SRC = <<-CR
  require "json"
  nt = {error: "x", code: 1}
  nt.to_json
  t = {1, ""}
  t.to_json
  pr = ->(x : Int32) { x }
  pr.to_s
  p2 = ->(x : Int32, y : String) { true }
  c = t.size
  n = nt.size
  a = nt.keys
  v = nt.values
  f = t.first
  l = t.last
  d = t[0]
  e = nt[:error]
  pc = pr.call(1)
  ar = pr.arity
  b = p2[1, "x"]
  m = t.map { |x| x }
  x = rand > 0.5 ? {1} : nil
  if x.responds_to?(:size)
    y = x
  end
  CR

describe "structural receivers (Tuple / NamedTuple / Proc)", tags: "slow" do
  it "resolves stdlib methods on tuple, named tuple and proc receivers" do
    c = FeatureClient.new({"src/main.cr" => SRC}, real_stdlib: true)
    begin
      c.open("src/main.cr")

      c.hover!("src/main.cr", "nt.to_json", 3).should contain "def Object#to_json() : String"
      c.hover!("src/main.cr", "}\nt.to_json", 5).should contain "def Object#to_json() : String"
      c.locations("textDocument/definition", "src/main.cr", "nt.to_json", 3).first.uri.should end_with "json/to_json.cr"
      c.locations("textDocument/definition", "src/main.cr", "}\nt.to_json", 5).first.uri.should end_with "json/to_json.cr"

      c.hover!("src/main.cr", "pr.to_s", 3).should_not be_nil

      {
        {"c = ", "Int32"},
        {"n = ", "Int32"},
        {"a = ", "Tuple(Symbol, Symbol)"},
        {"v = ", "Tuple(String, Int32)"},
        {"f = ", "Int32"},
        {"l = ", "String"},
        {"d = ", "Int32"},
        {"e = ", "String"},
        {"pc = ", "Int32"},
        {"ar = ", "Int32"},
        {"b = ", "Bool"},
      }.each do |(needle, type)|
        c.hover!("src/main.cr", needle).should contain "#{needle.rchop(" = ")} : #{type}\n"
      end

      c.hover!("src/main.cr", "m = ").should_not contain "m : Array(Int32)\n"
      c.hover!("src/main.cr", "y = ").should contain "y : Tuple(Int32)\n"
    ensure
      c.try(&.cleanup)
    end
  end

  it "completes named tuple members from ::NamedTuple", tags: "slow" do
    c = FeatureClient.new({"src/main.cr" => SRC}, real_stdlib: true)
    begin
      labels = c.completion_items("src/main.cr", c.pos("src/main.cr", "nt.to_json", 3)).map(&.["label"].as_s)
      labels.should contain "keys"
      labels.should_not contain "first"

      labels = c.completion_items("src/main.cr", c.pos("src/main.cr", "}\nt.to_json", 4)).map(&.["label"].as_s)
      labels.should contain "first"
    ensure
      c.try(&.cleanup)
    end
  end
end
