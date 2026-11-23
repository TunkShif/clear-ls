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
