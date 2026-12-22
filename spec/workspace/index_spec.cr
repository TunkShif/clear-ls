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

  it "evicts idle non-project views with an LRU while keeping the project view pinned" do
    with_project({
      "shard.yml"  => "name: x\ntargets:\n  x:\n    main: src/app.cr\n",
      "src/app.cr" => "class App; end\n",
      "tool1.cr"   => "class T1; end\n",
      "tool2.cr"   => "class T2; end\n",
      "tool3.cr"   => "class T3; end\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs).tap(&.load(workers: 1))
      idx.max_non_project_views = 2

      proj_map = idx.def_map
      t1 = vfs.id_for(VFS.uri_for(File.join(root, "tool1.cr")))
      t2 = vfs.id_for(VFS.uri_for(File.join(root, "tool2.cr")))
      t3 = vfs.id_for(VFS.uri_for(File.join(root, "tool3.cr")))

      m1 = idx.def_map_for(t1)
      m2 = idx.def_map_for(t2)
      # Touch t1 so t2 becomes least recently used when t3 is built.
      idx.def_map_for(t1).should be(m1)
      m3 = idx.def_map_for(t3)

      idx.live_map?(proj_map).should be_true
      idx.live_map?(m1).should be_true
      idx.live_map?(m3).should be_true
      idx.live_map?(m2).should be_false
      idx.built_def_map_for?(t2).should be_nil
      idx.built_def_map_for?(t1).should be(m1)
      idx.view_stats.should eq({"project" => 1, "file" => 2})

      # Re-requesting an evicted view rebuilds its DefMap cleanly.
      m2_rebuilt = idx.def_map_for(t2)
      m2_rebuilt.should_not be(m2)
      m2_rebuilt.lookup_path("T2").should_not be_nil
      idx.live_map?(proj_map).should be_true

      # Views with open editor buffers are protected while open, then evicted on close.
      t1_uri = VFS.uri_for(File.join(root, "tool1.cr"))
      t2_uri = VFS.uri_for(File.join(root, "tool2.cr"))
      t3_uri = VFS.uri_for(File.join(root, "tool3.cr"))
      vfs.open(t1_uri, File.read(File.join(root, "tool1.cr")), 1)
      vfs.open(t2_uri, File.read(File.join(root, "tool2.cr")), 1)
      vfs.open(t3_uri, File.read(File.join(root, "tool3.cr")), 1)
      m1_open = idx.def_map_for(t1)
      m2_open = idx.def_map_for(t2)
      m3_open = idx.def_map_for(t3)
      idx.live_map?(m1_open).should be_true
      idx.live_map?(m2_open).should be_true
      idx.live_map?(m3_open).should be_true
      vfs.close(t1_uri, reload: false)
      idx.evict_idle_views
      idx.live_map?(m1_open).should be_false
      idx.live_map?(m2_open).should be_true
      idx.live_map?(m3_open).should be_true
    end
  end

  it "updates plain defs in place across single and multi-view projects" do
    shared_src = <<-CR
      class Service
        def ping : Int32
          1
        end
      end
      CR
    app_src = "require \"./shared\"\n"
    spec_src = "require \"../src/app\"\nclass SpecOnly; end\n"

    with_project({
      "shard.yml"        => "name: multi\ntargets:\n  multi:\n    main: src/app.cr\n",
      "src/shared.cr"    => shared_src,
      "src/app.cr"       => app_src,
      "spec/app_spec.cr" => spec_src,
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)

      shared_uri = VFS.uri_for(File.join(root, "src/shared.cr"))
      spec_id = vfs.id_for(VFS.uri_for(File.join(root, "spec/app_spec.cr")))
      vfs.open(shared_uri, shared_src, 1)

      proj_map = idx.def_map
      spec_map = idx.def_map_for(spec_id)
      rebuilds = idx.rebuilds
      rebuilds.should eq 2

      proj_svc = proj_map.lookup_path("Service").not_nil!
      old_ping_id = proj_map[proj_svc].members["ping"].first.item.object_id

      edited = <<-CR
        class Service
          def ping : String
            "p"
          end

          def pong : Bool
            true
          end
        end
        CR
      changed, changes = idx.update_with_changes(vfs.change(shared_uri, 2, [{nil, nil, edited}], PositionEncoding::UTF16))
      changed.should be_false
      idx.rebuilds.should eq rebuilds
      idx.def_map.should be proj_map
      idx.def_map_for(spec_id).should be spec_map

      dc = changes.not_nil!
      dc.changed_names.should eq Set{"ping", "pong"}
      dc.removed_items.should eq [old_ping_id]

      [proj_map, spec_map].each do |m|
        svc = m.lookup_path("Service").not_nil!
        m[svc].members["ping"].first.item.signature.not_nil!.return_type.should eq "String"
        m[svc].members["pong"].size.should eq 1
      end
    end
  end

  it "is fail-closed and atomic across views when a second view rejects an in-place def edit" do
    shared_src = <<-CR
      class Target
        def alpha : Int32
          1
        end
      end
      CR
    app_src = "require \"./shared\"\n"
    spec_src = <<-CR
      class Target
        macro method_added(m)
          def tracked_{{m.name.id}}; end
        end
      end
      require "../src/app"
      CR

    with_project({
      "shard.yml"        => "name: atomic\ntargets:\n  atomic:\n    main: src/app.cr\n",
      "src/shared.cr"    => shared_src,
      "src/app.cr"       => app_src,
      "spec/app_spec.cr" => spec_src,
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)

      shared_uri = VFS.uri_for(File.join(root, "src/shared.cr"))
      shared_id = vfs.id_for(shared_uri)
      spec_id = vfs.id_for(VFS.uri_for(File.join(root, "spec/app_spec.cr")))
      vfs.open(shared_uri, shared_src, 1)

      proj_map = idx.def_map
      spec_map = idx.def_map_for(spec_id)
      rebuilds = idx.rebuilds
      proj_target = proj_map.lookup_path("Target").not_nil!
      old_entry = idx.entry?(shared_id).not_nil!

      edited = <<-CR
        class Target
          def alpha : Int32
            1
          end

          def beta : Int32
            2
          end
        end
        CR
      changed, changes = idx.update_with_changes(vfs.change(shared_uri, 2, [{nil, nil, edited}], PositionEncoding::UTF16))
      changed.should be_true
      changes.should be_nil

      # Before rebuild, neither old.items nor the accepting first view was partially mutated.
      proj_map[proj_target].members["beta"]?.should be_nil
      old_entry.items.items.first.children.map(&.name).should eq ["alpha"]

      rebuilt_proj = idx.def_map
      rebuilt_spec = idx.def_map_for(spec_id)
      rebuilt_proj.should_not be proj_map
      rebuilt_spec.should_not be spec_map
      idx.rebuilds.should eq rebuilds + 2

      rebuilt_proj[rebuilt_proj.lookup_path("Target").not_nil!].members["beta"].size.should eq 1
      sp_target = rebuilt_spec.lookup_path("Target").not_nil!
      rebuilt_spec[sp_target].members["beta"].size.should eq 1
      rebuilt_spec[sp_target].members["tracked_beta"].size.should eq 1
    end
  end

  it "invokes on_facts_delta with classified CompilerFacts delta counts when enabled" do
    with_project({
      "shard.yml"  => "name: delta_demo\nversion: 0.1.0\ntargets:\n  delta_demo:\n    main: src/app.cr\n",
      "src/app.cr" => "class Demo\n  custom_dsl :x\nend\n",
    }) do |root|
      vfs = VFS.new
      idx = Index.new(project(root), vfs)
      idx.load(workers: 1)

      app_path = File.join(root, "src/app.cr")
      idx.facts = CompilerFacts.new(
        [
          Compiler::Exporter::MethodFact.new("Ghost", false, "public", app_path, 1, 1, "g()"),
          Compiler::Exporter::MethodFact.new("Demo", false, "public", app_path, 2, 3, "gen_x()"),
        ],
        [] of Compiler::Exporter::IvarFact,
      )

      seen = [] of FactsDelta
      idx.on_facts_delta = ->(d : FactsDelta) { seen << d }
      idx.def_map

      seen.size.should eq 1
      seen.first.missing_owner_count.should eq 1
      seen.first.missing_member_count.should eq 1
      seen.first.missing_member_macro_count.should eq 1
      seen.first.entries.should be_empty
    end
  end
end
