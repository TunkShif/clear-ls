require "../support/feature_client"
require "../support/prelude"

describe "workspace scope" do
  files = {
    "shard.yml"                => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
    "src/app.cr"               => "require \"./item\"\nItem.new\n",
    "src/item.cr"              => "class Item\nend\n",
    "scripts/tool.cr"          => "require \"../src/item\"\nclass Helper\nend\nItem.new\n",
    "examples/other/shard.yml" => "name: other\n",
    "examples/other/src/o.cr"  => "class Item\nend\nclass Other\nend\nItem.new\n",
  }

  it "gives each program its own declarations" do
    with_client(files) do |c|
      u = c.open("src/app.cr")
      d = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/app.cr", "Item.new")})
      d.as_a.map(&.["uri"].as_s).should eq [c.uri("src/item.cr")]
      # The nested project and the script are not part of the program.
      c.server.index.def_map.lookup_path("Other").should be_nil
      c.server.index.def_map.lookup_path("Helper").should be_nil
      # The script sees what it requires.
      su = c.open("scripts/tool.cr")
      d = c.request("textDocument/definition", {textDocument: {uri: su}, position: c.pos("scripts/tool.cr", "Item.new")})
      d.as_a.map(&.["uri"].as_s).should eq [c.uri("src/item.cr")]
      # The nested project sees its own `Item` only.
      ou = c.open("examples/other/src/o.cr")
      d = c.request("textDocument/definition", {textDocument: {uri: ou}, position: c.pos("examples/other/src/o.cr", "Item.new")})
      d.as_a.map(&.["uri"].as_s).should eq [c.uri("examples/other/src/o.cr")]
    end
  end

  it "keeps loose files apart when there is no project" do
    with_client({"a.cr" => "class Item\nend\nItem.new\n", "b.cr" => "class Item\nend\n"}) do |c|
      u = c.open("a.cr")
      d = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("a.cr", "Item.new")})
      d.as_a.map(&.["uri"].as_s).should eq [c.uri("a.cr")]
    end
  end

  it "uses conventional src/<name>.cr and compiler.entries for the project DefMap" do
    # Conventional library shard: src/my-lib.cr is the root, so unrequired files in src/ stay out of the project view.
    with_client({
      "shard.yml"          => "name: my-lib\nversion: 0.1.0\n",
      "src/my-lib.cr"      => "require \"./my_lib/item\"\n",
      "src/my_lib/item.cr" => "class Item; end\n",
      "src/bind_gen.cr"    => "class GeneratorOnly; end\n",
    }) do |c|
      c.server.index.def_map.lookup_path("Item").should_not be_nil
      c.server.index.def_map.lookup_path("GeneratorOnly").should be_nil
    end

    # compiler.entries also drives the project DefMap when shard.yml has no targets and no src/<name>.cr.
    with_client({
      "shard.yml"      => "name: crystal-pg\nversion: 0.1.0\n",
      "src/pg.cr"      => "require \"./pg/conn\"\n",
      "src/pg/conn.cr" => "class Conn; end\n",
      "src/extra.cr"   => "class ExtraOnly; end\n",
    }, compiler: {enabled: false, entries: ["src/pg.cr"]}) do |c|
      c.server.index.def_map.lookup_path("Conn").should_not be_nil
      c.server.index.def_map.lookup_path("ExtraOnly").should be_nil
    end
  end

  it "finds the project above a client root inside it" do
    with_project_root = File.tempname("clear-ls-scope")
    Dir.mkdir_p(File.join(with_project_root, "src/sub"))
    File.write(File.join(with_project_root, "shard.yml"), "name: x\n")
    begin
      server = Server.new(Transport.new(IO::Memory.new, IO::Memory.new))
      server.project_factory = ->(root : String) { Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu") }
      server.dispatch({jsonrpc: "2.0", id: 1, method: "initialize", params: {rootUri: VFS.uri_for(File.join(with_project_root, "src/sub")), capabilities: {} of String => String}}.to_json)
      server.dispatch({jsonrpc: "2.0", method: "initialized", params: {} of String => String}.to_json)
      server.index.project.root.should eq with_project_root
    ensure
      FileUtils.rm_rf(with_project_root)
    end
  end
end

describe "spec program views" do
  files = {
    "shard.yml"               => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
    "src/app.cr"              => "class App\nend\n",
    "spec/spec_helper.cr"     => "require \"../src/app\"\nrequire \"./support/fixture\"\n",
    "spec/support/fixture.cr" => "class Fixture\nend\n",
    "spec/a/spec_helper.cr"   => "require \"../spec_helper\"\n",
    "spec/a/one_spec.cr"      => "require \"./spec_helper\"\nmodule OneSpec\n  class Helper\n  end\nend\nApp.new\n",
    "spec/two_spec.cr"        => "require \"./spec_helper\"\nOneSpec::Helper.new\nFixture.new\n",
    "scripts/tool.cr"         => "require \"../src/app\"\nOneSpec::Helper\n",
  }

  it "puts specs with one helper into one program" do
    with_client(files) do |c|
      one = c.open("spec/a/one_spec.cr")
      two = c.open("spec/two_spec.cr")
      idx = c.server.index
      id = ->(p : String) { c.server.vfs.id_for(c.uri(p)) }
      idx.def_map_for(id.call("spec/a/one_spec.cr")).should be(idx.def_map_for(id.call("spec/two_spec.cr")))
      # A spec sees another spec's helper types, like `crystal spec`.
      d = c.request("textDocument/definition", {textDocument: {uri: two}, position: c.pos("spec/two_spec.cr", "Helper")})
      d.as_a.map(&.["uri"].as_s).should eq [c.uri("spec/a/one_spec.cr")]
      # Support files required by the helper belong to that program.
      idx.def_map_for(id.call("spec/support/fixture.cr")).should be(idx.def_map_for(id.call("spec/two_spec.cr")))
      # Scripts don't see the specs; the project doesn't either.
      idx.def_map_for(id.call("scripts/tool.cr")).lookup_path("OneSpec").should be_nil
      idx.def_map.lookup_path("OneSpec").should be_nil
      idx.view_stats["spec"].should eq 1
    end
  end
end
