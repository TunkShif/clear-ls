require "../spec_helper"
require "file_utils"

include ClearLS

private def write_files(root : String, files : Hash(String, String)) : Nil
  files.each do |path, text|
    full = File.join(root, path)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, text)
  end
end

private SHARDS_INFO = <<-YAML
  ---
  version: 1.0
  shards:
    dep:
      git: https://example.com/dep.git
      version: 1.2.3
    local:
      path: ../local
  YAML

# A fake stdlib, a project with one versioned shard and one path
# dependency, and a cache directory, all under one temp dir.
private def with_setup(&)
  base = File.tempname("clear-ls-store")
  stdlib = File.join(base, "stdlib")
  write_files(stdlib, {"prelude.cr" => %(require "./object"), "object.cr" => "class Object\n  def same; end\nend"})
  {"a", "b"}.each do |name|
    write_files(File.join(base, name), {
      "shard.yml"          => "name: #{name}\ntargets:\n  #{name}:\n    main: src/main.cr",
      "src/main.cr"        => %(require "dep"\nrequire "local"\nclass #{name.upcase}; end),
      "lib/.shards.info"   => SHARDS_INFO,
      "lib/dep/src/dep.cr" => "module Dep\n  def self.hi; end\nend",
    })
    write_files(File.join(base, "local"), {"src/local.cr" => "module Local; end"})
    File.symlink(File.join(base, "local"), File.join(base, name, "lib/local"))
  end
  yield base, stdlib, File.join(base, "cache")
ensure
  FileUtils.rm_rf(base) if base
end

private def index(root : String, stdlib : String, cache : String) : Workspace::Index
  project = Workspace::Project.new(root, ["lib", stdlib], stdlib, "9.9.9", "x86_64-unknown-linux-gnu")
  idx = Workspace::Index.new(project, VFS.new)
  idx.store = Cache::Store.new(cache, stdlib, "9.9.9", root)
  idx.load(workers: 1)
  idx
end

private def types(idx) : Array(String)
  idx.def_map.types.map(&.full_name).sort
end

describe Cache::Store do
  it "lists versioned shards and skips path dependencies" do
    with_setup do |base, _, _|
      Cache::Store.shards(File.join(base, "a")).should eq({"dep" => "1.2.3"})
    end
  end

  it "shares stdlib and shard packs between projects" do
    with_setup do |base, stdlib, cache|
      a1 = index(File.join(base, "a"), stdlib, cache)
      a1.store.not_nil!.hits.should eq 0
      packs = Dir.children(File.join(cache, "packs")).sort
      packs.size.should eq 2
      packs.any?(&.starts_with?("stdlib-9.9.9-")).should be_true
      packs.should contain "shard-dep-1.2.3.pack"

      # Same project again, then a second project: stdlib and dep come
      # from the packs; project files and the path dependency don't.
      a2 = index(File.join(base, "a"), stdlib, cache)
      a2.store.not_nil!.hits.should eq 3
      a2.store.not_nil!.misses.should eq 0
      types(a2).should eq types(a1)
      b = index(File.join(base, "b"), stdlib, cache)
      b.store.not_nil!.hits.should eq 3
      types(b).should contain "Dep"
      types(b).should contain "Local"
    end
  end

  it "takes unchanged library files by size and mtime, without reading them" do
    with_setup do |base, stdlib, cache|
      index(File.join(base, "a"), stdlib, cache)
      a = index(File.join(base, "a"), stdlib, cache).store.not_nil!
      {a.hits, a.unchanged_hits}.should eq({3, 3})
      # Touched, same content: found by content.
      File.touch(File.join(stdlib, "object.cr"))
      a = index(File.join(base, "a"), stdlib, cache).store.not_nil!
      {a.hits, a.unchanged_hits, a.misses}.should eq({3, 2, 0})
      # Another checkout of the same shard version: its dep.cr has its own
      # mtime, so it is found by content; the stamp of the first stays.
      File.touch(File.join(base, "b/lib/dep/src/dep.cr"), Time.utc - 1.minute)
      b = index(File.join(base, "b"), stdlib, cache).store.not_nil!
      {b.hits, b.unchanged_hits}.should eq({3, 1})
      a = index(File.join(base, "a"), stdlib, cache).store.not_nil!
      a.unchanged_hits.should eq 2
    end
  end

  it "re-parses a patched shard file and keeps the shared entry" do
    with_setup do |base, stdlib, cache|
      index(File.join(base, "a"), stdlib, cache)
      File.write(File.join(base, "b/lib/dep/src/dep.cr"), "module Dep\n  def self.patched; end\nend")
      b = index(File.join(base, "b"), stdlib, cache)
      b.store.not_nil!.misses.should eq 1
      dep = b.def_map.lookup_path("Dep").not_nil!
      b.def_map.lookup_member(dep, "self.patched").size.should eq 1
      # Project a still gets the pristine entry.
      a = index(File.join(base, "a"), stdlib, cache)
      a.store.not_nil!.hits.should eq 3
      a.def_map.lookup_member(a.def_map.lookup_path("Dep").not_nil!, "self.hi").size.should eq 1
    end
  end

  it "adds newly required stdlib files to the pack" do
    with_setup do |base, stdlib, cache|
      index(File.join(base, "a"), stdlib, cache)
      File.write(File.join(stdlib, "json.cr"), "module JSON; end")
      File.write(File.join(base, "b/src/main.cr"), %(require "json"\nclass B; end))
      b = index(File.join(base, "b"), stdlib, cache)
      b.store.not_nil!.misses.should eq 1
      again = index(File.join(base, "b"), stdlib, cache)
      again.store.not_nil!.misses.should eq 0
      types(again).should contain "JSON"
    end
  end

  it "ignores packs of another Crystal version or a corrupt pack" do
    with_setup do |base, stdlib, cache|
      root = File.join(base, "a")
      index(root, stdlib, cache)
      other = Workspace::Index.new(Workspace::Project.new(root, ["lib", stdlib], stdlib, "10.0.0", "x86_64-unknown-linux-gnu"), VFS.new)
      other.store = Cache::Store.new(cache, stdlib, "10.0.0", root)
      other.load(workers: 1)
      other.store.not_nil!.hits.should eq 1 # the shard pack only

      Dir.glob(File.join(cache, "packs", "*.pack")).each { |p| File.write(p, "garbage") }
      idx = index(root, stdlib, cache)
      idx.store.not_nil!.hits.should eq 0
      types(idx).should contain "Dep"
    end
  end

  it "evicts packs unused for a month" do
    with_setup do |base, stdlib, cache|
      index(File.join(base, "a"), stdlib, cache)
      stale = File.join(cache, "packs", "shard-old-0.1.0.pack")
      File.write(stale, "x")
      File.touch(stale, Time.utc - 31.days)
      index(File.join(base, "a"), stdlib, cache)
      File.exists?(stale).should be_false
    end
  end

  it "shares shard expansion packs between two checkouts of the same shard version" do
    with_setup do |base, stdlib, cache|
      dep_src = <<-CR
        module Dep
          macro define_ping
            def self.ping : String
              "pong"
            end
          end
          define_ping
        end
        CR
      {"a", "b"}.each { |name| File.write(File.join(base, name, "lib/dep/src/dep.cr"), dep_src) }

      a = index(File.join(base, "a"), stdlib, cache)
      a_map = a.def_map
      a.flush_expansion_cache
      a.expansion_cache.misses.should eq 1
      a.expansion_cache.persistent_hits.should eq 0
      a_dep = a_map.lookup_path("Dep").not_nil!
      a_map.lookup_member(a_dep, "self.ping").size.should eq 1

      exp_pack = File.join(cache, "packs", "shard-dep-1.2.3.expansions.pack")
      File.file?(exp_pack).should be_true

      # Project b has a completely different checkout path for lib/dep/src/dep.cr,
      # yet hits the shared expansion pack via relative paths.
      b = index(File.join(base, "b"), stdlib, cache)
      b_map = b.def_map
      b.expansion_cache.persistent_hits.should eq 1
      b.expansion_cache.misses.should eq 0
      b_dep = b_map.lookup_path("Dep").not_nil!
      b_ping = b_map.lookup_member(b_dep, "self.ping").first
      b.entry?(b_ping.file).not_nil!.path.should eq File.join(base, "b/lib/dep/src/dep.cr")
    end
  end
end

describe "Cache::Store stdlib facts" do
  it "stores the stdlib's facts per target in the global layer" do
    with_setup do |base, stdlib, cache|
      store = Cache::Store.new(cache, stdlib, "9.9.9", File.join(base, "a"))
      linux = "x86_64-unknown-linux-gnu"
      store.read_stdlib_facts(linux).should be_nil
      m = [Compiler::Exporter::MethodFact.new("Int32", false, "public", "#{stdlib}/object.cr", 2, 3, "+(other : Int8) : Int32")]
      iv = [Compiler::Exporter::IvarFact.new("Object", "@x", "Int32")]
      facts = Workspace::CompilerFacts.new(m, iv, {"#{stdlib}/object.cr" => 7_u64})
      store.write_stdlib_facts(linux, facts)
      store.stdlib_facts_key(linux).not_nil!.should start_with "stdlib-facts-9.9.9-"
      # Another project on the same stdlib reads them; another target doesn't.
      other = Cache::Store.new(cache, stdlib, "9.9.9", File.join(base, "b"))
      other.read_stdlib_facts(linux).should eq facts
      other.read_stdlib_facts("aarch64-apple-darwin").should be_nil
      other.pack_keys.should contain other.stdlib_facts_key(linux)
      # Another Crystal version is another key.
      Cache::Store.new(cache, stdlib, "9.9.10", File.join(base, "a")).read_stdlib_facts(linux).should be_nil
    end
  end
end
