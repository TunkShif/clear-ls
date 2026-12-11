require "../spec_helper"
require "file_utils"

include ClearLS
include ClearLS::Workspace

private def with_project(files : Hash(String, String), &)
  root = File.tempname("clear-ls-ws")
  files.each do |path, text|
    full = File.join(root, path)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, text)
  end
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

private def project(root : String) : Project
  # No stdlib: keeps specs fast and independent of the installed compiler.
  Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
end

describe RequireResolver do
  it "resolves like the compiler's CrystalPath" do
    with_project({
      "src/app.cr"                   => "",
      "src/app/models/user.cr"       => "",
      "src/app/models/nested/x.cr"   => "",
      "src/helper.cr"                => "",
      "src/dir/dir.cr"               => "",
      "lib/kemal/src/kemal.cr"       => "",
      "lib/kemal/src/kemal/route.cr" => "",
      "lib/db/src/db/pool.cr"        => "",
    }) do |root|
      r = RequireResolver.new([File.join(root, "lib")])
      from = File.join(root, "src/app.cr")
      r.resolve("./helper", from).should eq [File.join(root, "src/helper.cr")]
      r.resolve("./helper.cr", from).should eq [File.join(root, "src/helper.cr")]
      r.resolve("./dir", from).should eq [File.join(root, "src/dir/dir.cr")]
      r.resolve("./app/models/*", from).should eq [File.join(root, "src/app/models/user.cr")]
      r.resolve("./app/models/**", from).should eq [
        File.join(root, "src/app/models/user.cr"), File.join(root, "src/app/models/nested/x.cr"),
      ]
      r.resolve("kemal", from).should eq [File.join(root, "lib/kemal/src/kemal.cr")]
      r.resolve("kemal/route", from).should eq [File.join(root, "lib/kemal/src/kemal/route.cr")]
      r.resolve("db/pool", from).should eq [File.join(root, "lib/db/src/db/pool.cr")]
      r.resolve("missing", from).should be_empty
      r.resolve("./missing", from).should be_empty
    end
  end

  it "resolves unsaved open buffers as files" do
    with_project({
      "src/app.cr"   => "",
      "src/dir/a.cr" => "",
    }) do |root|
      r = RequireResolver.new([File.join(root, "lib")])
      from = File.join(root, "src/app.cr")
      extra = File.join(root, "src/extra.cr")
      r.resolve("./extra", from).should be_empty
      r.unsaved = Set{extra}
      r.resolve("./extra", from).should eq [extra]
      # A glob finds an unsaved buffer in an existing directory.
      b = File.join(root, "src/dir/b.cr")
      r.unsaved = Set{extra, b}
      r.resolve("./dir/*", from).should eq [File.join(root, "src/dir/a.cr"), b]
    end
  end
end

describe Index do
  it "indexes workspace files and their require closure" do
    with_project({
      "shard.yml"                => "name: app",
      "src/app.cr"               => %(require "dep"\nrequire "./app/*"\nmodule App; end),
      "src/app/user.cr"          => "class App::User < Dep::Base; end",
      "lib/dep/src/dep.cr"       => "module Dep\n  class Base\n    def save; end\n  end\nend",
      "lib/unused/src/unused.cr" => "class Unused; end",
    }) do |root|
      idx = Index.new(project(root), VFS.new)
      idx.load(workers: 1)
      map = idx.def_map
      user = map.lookup_path("App::User").not_nil!
      map.lookup_member(user, "save").size.should eq 1
      # Unrequired shards are not indexed.
      map.lookup_path("Unused").should be_nil
    end
  end

  it "loads in parallel with the same result" do
    files = {"src/a.cr" => %(require "./b/*")}
    20.times { |i| files["src/b/f#{i}.cr"] = "class C#{i}\n  def m#{i}; end\nend" }
    with_project(files) do |root|
      seq = Index.new(project(root), VFS.new).tap(&.load(workers: 1))
      par = Index.new(project(root), VFS.new).tap(&.load(workers: 4))
      par.size.should eq seq.size
      par.def_map.types.map(&.full_name).sort.should eq seq.def_map.types.map(&.full_name).sort
    end
  end

  it "does not rebuild the DefMap for body-only edits" do
    with_project({"src/a.cr" => "class A\n  def foo\n    1\n  end\nend\n"}) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)
      idx.def_map
      rebuilds = idx.rebuilds

      uri = VFS.uri_for(File.join(root, "src/a.cr"))
      state = vfs.open(uri, File.read(File.join(root, "src/a.cr")), 1)
      idx.update(state).should be_false
      body_edit = vfs.change(uri, 2, [{LineCol.new(2, 4), LineCol.new(2, 5), "x + 2"}], PositionEncoding::UTF16)
      idx.update(body_edit).should be_false
      idx.def_map
      idx.rebuilds.should eq rebuilds

      decl_edit = vfs.change(uri, 3, [{LineCol.new(1, 9), LineCol.new(1, 9), "(y)"}], PositionEncoding::UTF16)
      idx.update(decl_edit).should be_true
      idx.def_map
      idx.rebuilds.should eq rebuilds + 1
    end
  end

  it "picks up new requires from edited files" do
    with_project({"src/a.cr" => "", "src/b.cr" => "class FromB; end"}) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)
      size = idx.size
      uri = VFS.uri_for(File.join(root, "src/a.cr"))
      state = vfs.open(uri, %(require "./b"), 1)
      idx.update(state).should be_true
      idx.size.should eq size
      # No shard.yml: a.cr is a loose file and sees what it requires.
      idx.def_map_for(state.id).lookup_path("FromB").should_not be_nil
    end
  end

  it "sorts spec view roots by path when FileIds were assigned in another order" do
    with_project({
      "shard.yml"           => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr"          => "class App\nend\n",
      "spec/spec_helper.cr" => "module SpecHelper\nend\n",
      "spec/z_spec.cr"      => "require \"./spec_helper\"\n",
      "spec/a_spec.cr"      => "require \"./spec_helper\"\n",
    }) do |root|
      vfs = VFS.new
      z_id = vfs.id_for(VFS.uri_for(File.join(root, "spec/z_spec.cr")))
      a_id = vfs.id_for(VFS.uri_for(File.join(root, "spec/a_spec.cr")))
      z_id.value.should be < a_id.value
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)
      roots = idx.view_for(a_id).roots
      names = roots.map { |id| File.basename(idx.entry?(id).not_nil!.path) }
      names.should eq ["a_spec.cr", "z_spec.cr"]
    end
  end

  it "drops a file required only inside a false reflection branch and keeps a macro require" do
    with_project({
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => <<-CR,
        {% if @top_level.class? %}
          require "./ghost"
        {% end %}
        require "./kept"
        macro pull
          require "./dyn"
        end
        pull
        CR
      "src/ghost.cr" => "class Ghost\nend\n",
      "src/kept.cr"  => "class Kept\nend\n",
      "src/dyn.cr"   => "class Dyn\nend\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)
      app = vfs.id_for(VFS.uri_for(File.join(root, "src/app.cr")))
      idx.entry_for_path?(File.join(root, "src/ghost.cr")).should_not be_nil
      map = idx.def_map_for(app)
      map.lookup_path("Ghost").should be_nil
      map.lookup_path("Kept").should_not be_nil
      map.lookup_path("Dyn").should_not be_nil
      names = idx.visible_files(app).map { |id| File.basename(idx.entry?(id).not_nil!.path) }
      names.includes?("app.cr").should be_true
      names.includes?("kept.cr").should be_true
      names.includes?("dyn.cr").should be_true
      names.includes?("ghost.cr").should be_false
    end
  end

  it "resolves false-branch and macro-only files on their first lookup" do
    with_project({
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => <<-CR,
        class App; end
        {% if @top_level.class? %}
          require "./ghost"
        {% end %}
        macro pull
          require "./dyn"
        end
        pull
        CR
      "src/ghost.cr" => "class Ghost; end",
      "src/dyn.cr"   => "class Dyn; end",
    }) do |root|
      vfs = VFS.new
      ghost = vfs.id_for(VFS.uri_for(File.join(root, "src/ghost.cr")))
      dyn = vfs.id_for(VFS.uri_for(File.join(root, "src/dyn.cr")))
      app = vfs.id_for(VFS.uri_for(File.join(root, "src/app.cr")))

      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      idx.rebuilds.should eq 0
      first = idx.def_map_for(ghost)
      first.lookup_path("Ghost").should_not be_nil
      first.lookup_path("App").should be_nil
      idx.def_map_for(ghost).should be first
      idx.visible_files(ghost).should eq Set{ghost}

      cold = Index.new(project(root), vfs).tap(&.load(workers: 1))
      cold.visible_files(dyn).should eq Set{app, dyn}
      cold.def_map_for(dyn).should be cold.def_map
      cold.rebuilds.should eq 1

      cold = Index.new(project(root), vfs).tap(&.load(workers: 1))
      cold.visible_files(ghost).should eq Set{ghost}
      cold.rebuilds.should eq 1 # Resolving project membership does not build the standalone map.
    end
  end

  it "refreshes cross-file macro spans in live maps and across cache hits" do
    definition = "macro gen\n  def emitted; end\nend\n"
    caller = "require \"./macros\"\ngen\n"
    with_project({
      "shard.yml"     => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr"    => caller,
      "src/macros.cr" => definition,
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      macro_uri = VFS.uri_for(File.join(root, "src/macros.cr"))
      macro_file = vfs.id_for(macro_uri)
      call_uri = VFS.uri_for(File.join(root, "src/app.cr"))
      call_file = vfs.id_for(call_uri)
      segments = ->(map : Semantics::DefMap) do
        map.expansions.for_file(call_file).find! { |exp| exp.macro_name == "gen" }.span_map.segments
          .select(&.kind.macro_def?).map do |seg|
          seg.file.should eq macro_file
          TextRange.new(seg.src_start, seg.src_end)
        end
      end

      map = idx.def_map
      map.expansions.for_file(macro_file).should be_empty
      original = segments.call(map)
      original.should_not be_empty
      padding = "# moved\n\n"
      idx.update(vfs.open(macro_uri, padding + definition, 1)).should be_false
      idx.def_map.should be map
      shifted = original.map { |r| TextRange.new(r.start + padding.bytesize.to_u32, r.end + padding.bytesize.to_u32) }
      segments.call(map).should eq shifted

      # Change declarations after the call without moving its range.
      hits = idx.expansion_cache.hits
      idx.update(vfs.open(call_uri, caller + "class Added; end\n", 1)).should be_true
      segments.call(idx.def_map).should eq shifted
      idx.expansion_cache.hits.should eq hits
      idx.update(vfs.open(call_uri, caller + "class Replaced; end\n", 2)).should be_true
      segments.call(idx.def_map).should eq shifted
      idx.expansion_cache.hits.should eq hits + 1
    end
  end
end

describe "DefIds and the word index" do
  it "names items by index path and finds files by word" do
    with_project({
      "shard.yml" => "name: x\ntargets:\n  x:\n    main: src/a.cr\n",
      "src/a.cr"  => "require \"./b\"\nclass A\n  def foo; end\n  def foo(x); end\nend\nA.new.foo\n",
      "src/b.cr"  => "class B\n  def bar?; end\nend\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)
      map = idx.def_map
      a = map.lookup_path("A").not_nil!
      sites = map[a].members["foo"]
      ids = sites.map { |s| idx.def_id(s).not_nil! }
      ids.map(&.path).should eq [[0, 0], [0, 1]] # overloads are distinct
      idx.item(ids[1]).not_nil!.same?(sites[1].item).should be_true

      a_id = vfs.id_for(VFS.uri_for(File.join(root, "src/a.cr")))
      b_id = vfs.id_for(VFS.uri_for(File.join(root, "src/b.cr")))
      idx.files_with_word("foo").should eq [a_id]
      idx.files_with_word("bar?").should eq [b_id]
      idx.files_with_word("B").should eq [b_id]

      # A body edit keeps the ids; an edit adding a word updates the index.
      uri = VFS.uri_for(File.join(root, "src/a.cr"))
      state = vfs.open(uri, File.read(File.join(root, "src/a.cr")) + "B.new.bar?\n", 1)
      idx.update(state).should be_false
      idx.def_id(sites[1]).should eq ids[1]
      idx.files_with_word("bar?").sort_by(&.value).should eq [a_id, b_id].sort_by(&.value)
    end
  end
end
