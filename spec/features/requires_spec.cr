require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

describe "require completion" do
  shard_yml = "name: app\nversion: 0.1.0\ndependencies:\n  web:\n    github: x/web\n  json:\n    github: x/json\ndevelopment_dependencies:\n  timecop:\n    github: x/timecop\n  missing:\n    github: x/missing\n"
  files = {
    "shard.yml"                  => shard_yml,
    "lib/web/shard.yml"          => "name: web\nversion: 1.2.3\ndescription: |\n  A web framework.\n",
    "lib/web/src/web.cr"         => "# Web things.\n#\n# More text.\nmodule Web; end\nclass Web::App; end\nprivate class Hidden; end\ndef web_helper; end\n",
    "lib/web/src/web/cli.cr"     => "module Web::CLI; end\n",
    "lib/web/src/web_cli.cr"     => "",
    "lib/json/src/json.cr"       => "module MyJSON; end\n", # shadows the stdlib's json
    "lib/timecop/src/timecop.cr" => "",
    "lib/dbx/src/dbx.cr"         => "", # transitive
    "src/app.cr"                 => "require \"web\"\nrequire \"uri\"\nmodule App; end\n",
    "src/models/user.cr"         => "",
    "src/models/post.cr"         => "",
    "src/empty_dir/.keep"        => "",
    "src/nested/nested.cr"       => "",
    "src/nested/part.cr"         => "",
  }

  labels = ->(line : String, extra : Hash(String, String)) do
    fs = files.merge(extra).merge({"src/main.cr" => line})
    items_at(fs, "src/main.cr", real_stdlib: true).map(&.["label"].as_s)
  end
  item = ->(line : String, label : String) do
    fs = files.merge({"src/main.cr" => line})
    items_at(fs, "src/main.cr", real_stdlib: true).find(&.["label"].==(label))
  end

  it "lists local files, directories and dir/dir.cr", tags: "slow" do
    l = labels.call("require \"./‸\n", {} of String => String)
    l.should contain "app"
    l.should contain "models/"
    l.should contain "nested/"
    l.should contain "nested"   # nested/nested.cr
    l.should_not contain "main" # the file itself
    l.should_not contain "empty_dir/"
    l.should_not contain "models" # a bare directory doesn't resolve
    labels.call("require \"./models/‸\n", {} of String => String).sort.should eq ["post", "user"]
    labels.call("require \"../src/models/u‸\n", {} of String => String).should eq ["user"]
  end

  it "replaces only the last segment", tags: "slow" do
    i = item.call("require \"./models/us‸\"\n", "user").not_nil!
    i["textEdit"]["newText"].should eq "user"
    i["textEdit"]["range"]["start"]["character"].should eq 18
    i["textEdit"]["range"]["end"]["character"].should eq 20
    i["kind"].should eq 17
  end

  it "offers direct shards by name only", tags: "slow" do
    l = labels.call("require \"‸\n", {} of String => String)
    l.should contain "web"
    l.should contain "timecop"     # development dependency
    l.should_not contain "dbx"     # transitive
    l.should_not contain "missing" # not installed
    l.should_not contain "web_cli"
    l.count("json").should eq 1 # the shard shadows the stdlib name
    item.call("require \"we‸\n", "web").not_nil!["detail"].as_s.should end_with "shard 1.2.3"
    # No subpaths for shards.
    labels.call("require \"web/‸\n", {} of String => String).should be_empty
  end

  it "lists the stdlib one level at a time, internals hidden, no globs", tags: "slow" do
    l = labels.call("require \"‸\n", {} of String => String)
    %w(http yaml uri option_parser spec).each { |n| l.should contain n }
    %w(array string prelude crystal compiler llvm lib_c lib_z docs_main).each { |n| l.should_not contain n }
    l.any?(&.includes?('*')).should be_false
    l.should_not contain "http/" # `http.cr` and `http/`: one item
    h = labels.call("require \"http/‸\n", {} of String => String)
    h.should contain "client"
    h.should contain "server"
    h.any?(&.includes?('*')).should be_false
    labels.call("require \"openssl/‸\n", {} of String => String).any?(&.starts_with?("lib_")).should be_false
  end

  it "describes indexed files and shards", tags: "slow" do
    w = item.call("require \"we‸\n", "web").not_nil!
    w["detail"].should eq "Web, Web::App, web_helper — shard 1.2.3"
    w["documentation"]["value"].should eq "A web framework." # shard.yml first
    a = item.call("require \"./ap‸\n", "app").not_nil!
    a["detail"].should eq "App — file"
    item.call("require \"ur‸\n", "uri").not_nil!["detail"].as_s.should start_with "URI"
    item.call("require \"ht‸\n", "http").not_nil!["detail"].should eq "stdlib (also http/)" # not required anywhere
    # Not indexed (nothing requires it): the plain detail, no parse.
    item.call("require \"./models/u‸\n", "user").not_nil!["detail"].should eq "file"
  end

  it "skips requires already written and answers nothing outside require strings", tags: "slow" do
    labels.call("require \"./app\"\nrequire \"./‸\n", {} of String => String).should_not contain "app"
    # Issue #51: `require` text inside comments or heredocs is not a real require.
    labels.call("# require \"./app\"\nrequire \"./‸\n", {} of String => String).should contain "app"
    labels.call("doc = <<-TXT\nrequire \"./app\"\nTXT\nrequire \"./‸\n", {} of String => String).should contain "app"
    labels.call("x = \"./‸\n", {} of String => String).should be_empty
    labels.call("# see a/‸\n", {} of String => String).should be_empty
  end

  it "only suggests strings that resolve to the file they name (stdlib round trip)", tags: "slow" do
    c = FeatureClient.new({"src/main.cr" => ""}, real_stdlib: true)
    begin
      project = c.server.index.project
      std = project.stdlib_dir.not_nil!
      checked = 0
      dirs = [""] + Dir.glob(File.join(std, "**/")).map { |d| d.lchop(std).lchop('/') }.reject(&.empty?)
      dirs.each do |d|
        rc = IDE::RequireCompletion.new(project, File.join(c.root, "src/main.cr"))
        rc.items(IDE::RequireCompletion::Context.new(d, 0, 0)).each do |i|
          next if i.directory
          project.resolver.resolve("#{d}#{i.label}", nil).first?.should eq(i.target), "#{d}#{i.label}"
          checked += 1
        end
      end
      # Every stdlib file except prelude-loaded ones and internals (386
      # with Crystal 1.22).
      checked.should be > 300
    ensure
      c.cleanup
    end
  end
end

describe "written requires keep resolving" do
  it "goes to shard subpaths, transitive shards and globs", tags: "slow" do
    files = {
      "shard.yml"              => "name: app\nversion: 0.1.0\ndependencies:\n  web:\n    github: x/web\n",
      "lib/web/src/web.cr"     => "",
      "lib/web/src/web/cli.cr" => "",
      "lib/dbx/src/dbx.cr"     => "",
      "src/a/x.cr"             => "",
      "src/main.cr"            => "require \"web/cli\"\nrequire \"dbx\"\nrequire \"./a/*\"\n",
    }
    c = FeatureClient.new(files, real_stdlib: true)
    begin
      u = c.open("src/main.cr")
      {0 => "lib/web/src/web/cli.cr", 1 => "lib/dbx/src/dbx.cr", 2 => "src/a/x.cr"}.each do |line, target|
        r = c.request("textDocument/definition", {textDocument: {uri: u}, position: {line: line, character: 11}})
        defs = r.as_a? || [r]
        defs.map(&.["uri"].as_s).should contain(c.uri(target))
      end
    ensure
      c.cleanup
    end
  end
end

describe "definition of requires" do
  it "goes to required files" do
    with_client(APP) do |c|
      u = c.open("src/app.cr")
      defs = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/app.cr", "dep\"")})
      defs[0]["uri"].should eq c.uri("lib/dep/src/dep.cr")
      links = c.request("textDocument/documentLink", {textDocument: {uri: u}})
      links.as_a.map(&.["target"].as_s).should eq [c.uri("src/models"), c.uri("lib/dep/src/dep.cr")]
    end
  end

  it "lists every file of a glob require" do
    with_client({
      "src/app.cr"      => "require \"./models/*\"\nrequire \"./one\"\n",
      "src/one.cr"      => "",
      "src/models/a.cr" => "",
      "src/models/b.cr" => "",
    }) do |c|
      u = c.open("src/app.cr")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "models")})
      h["contents"]["value"].as_s.should eq "```\nmodels/a.cr\nmodels/b.cr\n```\n\n2 files"
      defs = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/app.cr", "models")})
      defs.as_a.map(&.["uri"].as_s).should eq [c.uri("src/models/a.cr"), c.uri("src/models/b.cr")]
      # A single file keeps the absolute-path hover.
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "one")})
      h["contents"]["value"].as_s.should eq "```\n#{File.join(c.root, "src/one.cr")}\n```"
      links = c.request("textDocument/documentLink", {textDocument: {uri: u}})
      links.as_a.map(&.["target"].as_s).should eq [c.uri("src/models"), c.uri("src/one.cr")]
    end
  end
end
