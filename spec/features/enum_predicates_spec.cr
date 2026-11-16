require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    enum Color
      Red
      Green
    end

    c = Color::Red
    p c.red?
    c.
    CR
}

describe "enum member predicates" do
  it "completes, hovers and goes to the member without compiler facts" do
    with_client(APP, PRELUDE_FILES) do |c|
      labels = c.completion_items("src/app.cr", c.pos("src/app.cr", "\nc.", 3)).map(&.["label"].as_s)
      labels.should contain "red?"
      labels.should contain "green?"
      c.hover("src/app.cr", "red?", open: true).not_nil!.should contain "Color#red?() : Bool"
      defs = c.locations("textDocument/definition", "src/app.cr", "red?", 1, open: true)
      defs.map { |l| {l.line, l.character} }.should eq [{2, 2}] # `Red` (1-based line)
    end
  end

  it "keeps one item per predicate with compiler facts", tags: "slow" do
    valid = APP.merge({"src/app.cr" => APP["src/app.cr"].rchop("c.")})
    with_client(valid, PRELUDE_FILES, compiler: COMPILER_ON) do |c|
      c.open("src/app.cr")
      c.wait_compiler
      # The check reported `Color#red?` (at `Red`); it adds nothing.
      c.server.index.facts.methods.map(&.header).should contain "red?()"
      map = c.server.index.def_map
      sites = map[map.lookup_path("Color").not_nil!].members["red?"]
      sites.map(&.item.origin).should eq [ClearLS::Items::Origin::Macro]
    end
  end
end
