require "../support/feature_client"
require "../support/prelude"

private def sig_help(source : String, cursor_marker = "|") : JSON::Any
  text, pos = split_cursor(source, cursor_marker)
  c = FeatureClient.new({"src/calls.cr" => text}, PRELUDE_FILES)
  c.request("textDocument/signatureHelp", {textDocument: {uri: c.open("src/calls.cr")}, position: pos})
ensure
  c.try(&.cleanup)
end

private def labels_and_active(res : JSON::Any) : Array({String, String?})
  res["signatures"].as_a.map do |s|
    ap = s["activeParameter"].as_i?
    param = ap.try do |i|
      l = s["parameters"][i]["label"].as_a.map(&.as_i)
      s["label"].as_s[l[0]...l[1]]
    end
    {s["label"].as_s, param}
  end
end

describe "signature help" do
  it "shows viable overloads first with the active parameter" do
    res = sig_help("def run(io : IO)\n  io.gets(|\nend\n")
    got = labels_and_active(res)
    got.size.should eq 5
    got.map(&.[0]).should contain("gets(limit : Int, chomp : Bool = false) : String?")
    got.find! { |(l, _)| l.starts_with?("gets(limit") }[1].should eq "limit : Int"
    # `'x', ` binds the Char overloads; the active parameter moves.
    got = labels_and_active(sig_help("def run(io : IO)\n  io.gets('x', |)\nend\n"))
    got[0].should eq({"gets(delimiter : Char, chomp : Bool = false) : String?", "chomp : Bool = false"})
    got[1].should eq({"gets(delimiter : Char, limit : Int, chomp = false) : String?", "limit : Int"})
  end

  it "follows named arguments and nested calls" do
    got = labels_and_active(sig_help("def run(io : IO)\n  io.gets(chomp: |)\nend\n"))
    got[0].should eq({"gets(chomp : Bool = true) : String?", "chomp : Bool = true"})
    got = labels_and_active(sig_help("def run(io : IO, s : String)\n  io.gets(s.split(|\nend\n"))
    got.map(&.[0]).should eq ["split(sep : String) : Array(String)"]
    sig_help("def run(io : IO)\n  io.gets(\"(\", |)\nend\n")["signatures"][0]["label"].as_s.should start_with("gets(delimiter : String")
  end

  it "returns nothing outside calls" do
    sig_help("def run(io : IO)\n  x = (1 + |)\nend\n").raw.should be_nil
  end

  # #67: comments inside parameter lists must not appear as parameters or break overload matching.
  it "ignores comments inside multi-line parameter lists" do
    src = <<-CR
      class Route
        def self.with(
          id,
          # optional params
          node = nil,
          anchor : String? = nil,
        ) : String
          "/\#{id}"
        end
      end

      def run
        Route.with(id: 1, |)
      end
      CR
    got = labels_and_active(sig_help(src))
    got.should eq [{"with(id, node = nil, anchor : String? = nil) : String", "node = nil"}]
  end
end
