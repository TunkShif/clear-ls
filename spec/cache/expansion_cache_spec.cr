require "../spec_helper"
require "file_utils"

private module ExpansionCacheSpecHelper
  extend self

  def write_files(root : String, files : Hash(String, String)) : Nil
    files.each do |rel, text|
      full = File.join(root, rel)
      Dir.mkdir_p(File.dirname(full))
      File.write(full, text)
    end
  end

  def make_index(
    root : String,
    stdlib : String,
    cache_dir : String,
    *,
    vfs : ClearLS::VFS = ClearLS::VFS.new,
    crystal_version : String = "1.15.0",
    extra_flags : Array(String) = [] of String,
  ) : {ClearLS::Workspace::Index, ClearLS::VFS}
    project = ClearLS::Workspace::Project.new(
      root,
      ["lib", stdlib],
      stdlib,
      crystal_version,
      "x86_64-unknown-linux-gnu",
    )
    extra_flags.each { |f| project.flags << f }
    idx = ClearLS::Workspace::Index.new(project, vfs)
    idx.store = ClearLS::Cache::Store.new(cache_dir, stdlib, crystal_version, root)
    idx.load(workers: 1)
    {idx, vfs}
  end

  def expansion_packs(cache_dir : String) : Array(String)
    packs_dir = File.join(cache_dir, "packs")
    return [] of String unless Dir.exists?(packs_dir)
    Dir.children(packs_dir).select(&.ends_with?(".expansions.pack")).map { |f| File.join(packs_dir, f) }
  end
end

describe "Persistent expansion cache" do
  it "round-trips pure and FlagRead/VersionRead expansions with SpanMap, VIRTUAL_FILE_ID, raw_tree, and skipped_file" do
    base = File.tempname("clear-ls-exp-rt")
    stdlib = File.join(base, "stdlib")
    project_root = File.join(base, "app")
    cache_dir = File.join(base, "cache")

    ExpansionCacheSpecHelper.write_files(stdlib, {
      "prelude.cr" => "require \"./macros\"\nrequire \"./body\"\n",
      "macros.cr"  => "macro emit(name)\n  def {{name.id}} : Int32\n    1\n  end\nend\n",
      "body.cr"    => "class Sample\n  emit foo\nend\n",
    })
    ExpansionCacheSpecHelper.write_files(project_root, {
      "shard.yml"   => "name: app\ntargets:\n  app:\n    main: src/main.cr\n",
      "src/main.cr" => "class App; end\n",
    })

    store1 = ClearLS::Cache::Store.new(cache_dir, stdlib, "1.15.0", project_root)
    tree = ClearLS::Items::Lower.lower(ClearLS::Syntax::Parser.new.parse("def foo : Int32\n  1\nend"))
    macros_path = File.join(stdlib, "macros.cr")
    body_path = File.join(stdlib, "body.cr")

    recorded = store1.record_expansion(
      macro_path: macros_path,
      macro_range: ClearLS::TextRange.new(0_u32, 40_u32),
      macro_fingerprint: 0xABCD_u64,
      call_path: body_path,
      call_range: ClearLS::TextRange.new(15_u32, 23_u32),
      call_text_hash: 0x1234_u64,
      scope_full_name: "Sample",
      owner_kind: ClearLS::Items::ItemKind::Class.value.to_u8,
      text: "def foo : Int32\n  1\nend",
      span_map_call_path: body_path,
      span_map_call_range: ClearLS::TextRange.new(15_u32, 23_u32),
      span_map_segments: [
        ClearLS::Cache::PersistedSpanSegment.new(0_u32, 4_u32, macros_path, 16_u32, 20_u32, ClearLS::Macros::SpanKind::MacroDef, false),
        ClearLS::Cache::PersistedSpanSegment.new(4_u32, 7_u32, body_path, 20_u32, 23_u32, ClearLS::Macros::SpanKind::Exact, true),
        ClearLS::Cache::PersistedSpanSegment.new(7_u32, 23_u32, nil, 0_u32, 16_u32, ClearLS::Macros::SpanKind::CallSite, false),
      ],
      raw_fingerprint: tree.fingerprint,
      skipped_file: true,
      reads: [
        ClearLS::Cache::PersistedRead.flag("linux", true),
        ClearLS::Cache::PersistedRead.version("1.15.0"),
      ],
      raw_tree: tree,
    )
    recorded.should be_true
    store1.flush_expansions

    # Read back through a fresh Store instance (cold load from disk).
    store2 = ClearLS::Cache::Store.new(cache_dir, stdlib, "1.15.0", project_root)
    found = store2.lookup_expansions(
      macros_path,
      ClearLS::TextRange.new(0_u32, 40_u32),
      0xABCD_u64,
      body_path,
      ClearLS::TextRange.new(15_u32, 23_u32),
      0x1234_u64,
      "Sample",
      ClearLS::Items::ItemKind::Class.value.to_u8,
    )
    found.should_not be_nil
    prefix, variants = found.not_nil!
    prefix.should eq(stdlib + "/")
    variants.size.should eq 1
    entry = variants[0]
    entry.text.should eq "def foo : Int32\n  1\nend"
    entry.span_map.call_path.should eq "body.cr"
    entry.span_map.segments.size.should eq 3
    entry.span_map.segments[0].path.should eq "macros.cr"
    entry.span_map.segments[0].kind.should eq ClearLS::Macros::SpanKind::MacroDef
    entry.span_map.segments[1].path.should eq "body.cr"
    entry.span_map.segments[1].kind.should eq ClearLS::Macros::SpanKind::Exact
    entry.span_map.segments[1].from_yield.should be_true
    entry.span_map.segments[2].path.should be_nil # VIRTUAL_FILE_ID sentinel
    entry.span_map.segments[2].kind.should eq ClearLS::Macros::SpanKind::CallSite
    entry.raw_fingerprint.should eq tree.fingerprint
    entry.skipped_file.should be_true
    entry.reads.should eq [
      ClearLS::Cache::PersistedRead.flag("linux", true),
      ClearLS::Cache::PersistedRead.version("1.15.0"),
    ]
    entry.raw_tree.not_nil!.fingerprint.should eq tree.fingerprint

    # Rejects an entry whose SpanSegment points outside the pack root.
    outside_ok = store2.record_expansion(
      macro_path: macros_path,
      macro_range: ClearLS::TextRange.new(0_u32, 40_u32),
      macro_fingerprint: 0xABCD_u64,
      call_path: body_path,
      call_range: ClearLS::TextRange.new(1_u32, 2_u32),
      call_text_hash: 0x9999_u64,
      scope_full_name: "Sample",
      owner_kind: ClearLS::Items::ItemKind::Class.value.to_u8,
      text: "def bar; end",
      span_map_call_path: body_path,
      span_map_call_range: ClearLS::TextRange.new(1_u32, 2_u32),
      span_map_segments: [
        ClearLS::Cache::PersistedSpanSegment.new(0_u32, 5_u32, File.join(project_root, "src/main.cr"), 0_u32, 5_u32, ClearLS::Macros::SpanKind::Exact, false),
      ],
      raw_fingerprint: 1_u64,
      skipped_file: false,
      reads: [] of ClearLS::Cache::PersistedRead,
      raw_tree: nil,
    )
    outside_ok.should be_false

    # Corrupt expansion pack on disk fails closed without raising.
    packs = ExpansionCacheSpecHelper.expansion_packs(cache_dir)
    packs.size.should eq 1
    File.write(packs[0], "corrupted pack bytes")
    store3 = ClearLS::Cache::Store.new(cache_dir, stdlib, "1.15.0", project_root)
    store3.lookup_expansions(
      macros_path,
      ClearLS::TextRange.new(0_u32, 40_u32),
      0xABCD_u64,
      body_path,
      ClearLS::TextRange.new(15_u32, 23_u32),
      0x1234_u64,
      "Sample",
      ClearLS::Items::ItemKind::Class.value.to_u8,
    ).should be_nil
  ensure
    FileUtils.rm_rf(base) if base
  end

  it "remaps FileIds across processes with reversed VFS interning order and loads def bodies via IDE::Typing#def_node" do
    base = File.tempname("clear-ls-exp-remap")
    stdlib = File.join(base, "stdlib")
    project_root = File.join(base, "app")
    cache_dir = File.join(base, "cache")

    ExpansionCacheSpecHelper.write_files(stdlib, {
      "prelude.cr"  => "require \"./a_macros\"\nrequire \"./b_types\"\n",
      "a_macros.cr" => <<-CR,
        macro make_pair(name)
          def {{name.id}}_synth : Int32
            42
          end
          {{ yield }}
        end

        module HookMod
          macro included
            def from_hook : String
              "ok"
            end
          end
        end
        CR
      "b_types.cr" => <<-CR,
        class Target
          include HookMod
          make_pair alpha do
            def alpha_yielded : Bool
              true
            end
          end

          {% for m in [:one, :two] %}
            def item_{{m.id}} : Int32
              1
            end
          {% end %}
        end
        CR
    })
    ExpansionCacheSpecHelper.write_files(project_root, {
      "shard.yml"   => "name: app\ntargets:\n  app:\n    main: src/main.cr\n",
      "src/main.cr" => "class App; end\n",
      "src/c.cr"    => "class ExtraC; end\n",
    })

    path_a = File.join(stdlib, "a_macros.cr")
    path_b = File.join(stdlib, "b_types.cr")
    path_c = File.join(project_root, "src/c.cr")

    # Process #1: intern A, then B -> FileIds 0, 1
    vfs1 = ClearLS::VFS.new
    id_a1 = vfs1.id_for(ClearLS::VFS.uri_for(path_a))
    id_b1 = vfs1.id_for(ClearLS::VFS.uri_for(path_b))
    id_a1.value.should eq 0_u32
    id_b1.value.should eq 1_u32

    idx1, _ = ExpansionCacheSpecHelper.make_index(project_root, stdlib, cache_dir, vfs: vfs1)
    map1 = idx1.def_map
    idx1.flush_expansion_cache

    idx1.expansion_cache.persistent_hits.should eq 0
    idx1.expansion_cache.misses.should be >= 3 # make_pair, included hook, {% for %}

    # Process #2: brand-new VFS with REVERSE interning order (C, then B, then A)
    vfs2 = ClearLS::VFS.new
    id_c2 = vfs2.id_for(ClearLS::VFS.uri_for(path_c))
    id_b2 = vfs2.id_for(ClearLS::VFS.uri_for(path_b))
    id_a2 = vfs2.id_for(ClearLS::VFS.uri_for(path_a))
    id_c2.value.should eq 0_u32
    id_b2.value.should eq 1_u32
    id_a2.value.should eq 2_u32
    id_a2.should_not eq id_a1

    idx2, _ = ExpansionCacheSpecHelper.make_index(project_root, stdlib, cache_dir, vfs: vfs2)
    map2 = idx2.def_map

    # All 3 stdlib depth-0 expansions hit the persistent cache and skip the interpreter!
    idx2.expansion_cache.persistent_hits.should be >= 3
    idx2.expansion_cache.misses.should eq 0

    target2 = map2.lookup_path("Target").not_nil!

    # Synthesized def from make_pair: points to VFS #2's b_types.cr and def_node loads from ExpansionStore.
    synth_sites = map2.lookup_member(target2, "alpha_synth")
    synth_sites.size.should eq 1
    synth_site = synth_sites[0]
    synth_site.file.should eq id_b2
    synth_site.item.origin.macro?.should be_true
    synth_site.item.expansion.should_not be_nil

    typing2 = ClearLS::IDE::Typing.new(map2, vfs2)
    synth_node = typing2.def_node(synth_site)
    synth_node.should_not be_nil
    synth_node.not_nil!.text.should contain("def alpha_synth : Int32")
    synth_node.not_nil!.text.should contain("42")

    # Exact-source yielded def: points to VFS #2's b_types.cr and exact source range.
    yielded_sites = map2.lookup_member(target2, "alpha_yielded")
    yielded_sites.size.should eq 1
    yielded_site = yielded_sites[0]
    yielded_site.file.should eq id_b2
    yielded_site.item.exact_source?.should be_true
    yielded_node = typing2.def_node(yielded_site)
    yielded_node.should_not be_nil
    yielded_node.not_nil!.text.should contain("def alpha_yielded : Bool")

    # Hook def and inline {% for %} defs: also remapped to VFS #2's b_types.cr and loadable via Typing#def_node.
    hook_site = map2.lookup_member(target2, "from_hook").first
    hook_site.file.should eq id_b2
    typing2.def_node(hook_site).not_nil!.text.should contain(%("ok"))

    item_one_site = map2.lookup_member(target2, "item_one").first
    item_one_site.file.should eq id_b2
    typing2.def_node(item_one_site).not_nil!.text.should contain("def item_one : Int32")

    # MacroDef segments in SpanMap must reference VFS #2's id_a2 (NOT VFS #1's id_a1!).
    make_pair_exp = map2.expansions.for_file(id_b2).find { |e| e.macro_name == "make_pair" }.not_nil!
    macro_def_segs = make_pair_exp.span_map.segments.select(&.kind.macro_def?)
    macro_def_segs.should_not be_empty
    macro_def_segs.all? { |s| s.file == id_a2 }.should be_true

    # Member lists match Process #1 identically.
    target1 = map1.lookup_path("Target").not_nil!
    map2[target2].members.keys.sort.should eq map1[target1].members.keys.sort
  ensure
    FileUtils.rm_rf(base) if base
  end

  it "validates FlagRead and VersionRead variants on lookup and supports multi-flag projects" do
    base = File.tempname("clear-ls-exp-flags")
    stdlib = File.join(base, "stdlib")
    project_root = File.join(base, "app")
    cache_dir = File.join(base, "cache")

    ExpansionCacheSpecHelper.write_files(stdlib, {
      "prelude.cr" => "require \"./flagged\"\n",
      "flagged.cr" => <<-CR,
        macro emit_flagged
          {% if flag?(:foo) %}
            def has_foo : Bool
              true
            end
          {% else %}
            def no_foo : Bool
              false
            end
          {% end %}
        end

        macro emit_ver
          {% if compare_versions(Crystal::VERSION, "1.16.0") >= 0 %}
            def v16 : Int32
              16
            end
          {% else %}
            def v15 : Int32
              15
            end
          {% end %}
        end

        class Box
          emit_flagged
          emit_ver
        end
        CR
    })
    ExpansionCacheSpecHelper.write_files(project_root, {
      "shard.yml"   => "name: app\ntargets:\n  app:\n    main: src/main.cr\n",
      "src/main.cr" => "class App; end\n",
    })

    # Cold run WITH -Dfoo (Crystal 1.15.0)
    idx_foo1, _ = ExpansionCacheSpecHelper.make_index(
      project_root, stdlib, cache_dir,
      crystal_version: "1.15.0",
      extra_flags: ["foo"],
    )
    map_foo1 = idx_foo1.def_map
    idx_foo1.flush_expansion_cache
    box1 = map_foo1.lookup_path("Box").not_nil!
    map_foo1.lookup_member(box1, "has_foo").size.should eq 1
    map_foo1.lookup_member(box1, "no_foo").should be_empty
    map_foo1.lookup_member(box1, "v15").size.should eq 1
    idx_foo1.expansion_cache.misses.should eq 2
    idx_foo1.expansion_cache.persistent_hits.should eq 0

    # Warm run WITH -Dfoo: hits persistent cache for both macros!
    idx_foo2, _ = ExpansionCacheSpecHelper.make_index(
      project_root, stdlib, cache_dir,
      crystal_version: "1.15.0",
      extra_flags: ["foo"],
    )
    map_foo2 = idx_foo2.def_map
    box2 = map_foo2.lookup_path("Box").not_nil!
    map_foo2.lookup_member(box2, "has_foo").size.should eq 1
    map_foo2.lookup_member(box2, "no_foo").should be_empty
    idx_foo2.expansion_cache.persistent_hits.should eq 2
    idx_foo2.expansion_cache.misses.should eq 0

    # Run WITHOUT -Dfoo: emit_flagged is REJECTED (misses & re-interprets), emit_ver hits!
    idx_nofoo1, _ = ExpansionCacheSpecHelper.make_index(
      project_root, stdlib, cache_dir,
      crystal_version: "1.15.0",
      extra_flags: [] of String,
    )
    map_nofoo1 = idx_nofoo1.def_map
    idx_nofoo1.flush_expansion_cache
    box_nf1 = map_nofoo1.lookup_path("Box").not_nil!
    map_nofoo1.lookup_member(box_nf1, "no_foo").size.should eq 1
    map_nofoo1.lookup_member(box_nf1, "has_foo").should be_empty
    idx_nofoo1.expansion_cache.persistent_hits.should eq 1 # emit_ver hit
    idx_nofoo1.expansion_cache.misses.should eq 1          # emit_flagged rejected & re-interpreted

    # Both -Dfoo and non-foo variants now coexist in the same pack -> both hit cleanly!
    idx_foo3, _ = ExpansionCacheSpecHelper.make_index(
      project_root, stdlib, cache_dir,
      crystal_version: "1.15.0",
      extra_flags: ["foo"],
    )
    idx_foo3.def_map
    idx_foo3.expansion_cache.persistent_hits.should eq 2
    idx_foo3.expansion_cache.misses.should eq 0

    idx_nofoo2, _ = ExpansionCacheSpecHelper.make_index(
      project_root, stdlib, cache_dir,
      crystal_version: "1.15.0",
      extra_flags: [] of String,
    )
    idx_nofoo2.def_map
    idx_nofoo2.expansion_cache.persistent_hits.should eq 2
    idx_nofoo2.expansion_cache.misses.should eq 0

    # VersionRead mismatch: Crystal 1.16.0 rejects the 1.15.0 version pack (separate stdlib pack key too).
    idx_v16, _ = ExpansionCacheSpecHelper.make_index(
      project_root, stdlib, cache_dir,
      crystal_version: "1.16.0",
      extra_flags: ["foo"],
    )
    map_v16 = idx_v16.def_map
    box_v16 = map_v16.lookup_path("Box").not_nil!
    map_v16.lookup_member(box_v16, "v16").size.should eq 1
    map_v16.lookup_member(box_v16, "v15").should be_empty
  ensure
    FileUtils.rm_rf(base) if base
  end

  it "never persists PathRead, TypeMetaRead, failed, depth > 0, generated-macro, or workspace-local expansions" do
    base = File.tempname("clear-ls-exp-excl")
    stdlib = File.join(base, "stdlib")
    project_root = File.join(base, "app")
    cache_dir = File.join(base, "cache")

    ExpansionCacheSpecHelper.write_files(stdlib, {
      "prelude.cr"    => "require \"./exclusions\"\n",
      "exclusions.cr" => <<-CR,
        VAL = 99

        # TypeMetaRead (@type.name) -> MUST NOT persist
        macro uses_type_meta
          def owner_name
            {{@type.name.stringify}}
          end
        end

        # PathRead (constant lookup) -> MUST NOT persist
        macro uses_path_read
          def the_val
            {{VAL}}
          end
        end

        # Failing expansion (emits invalid syntax) -> MUST NOT persist
        macro broken_syntax
          {{"def broken(".id}}
        end

        # Outer pure macro that calls a nested (depth == 1) macro AND generates a macro!
        macro inner_nested
          def nested_def; end
        end

        macro outer_with_nested
          inner_nested
          macro generated_macro
            def from_generated; end
          end
        end

        # Pure macro called from workspace (not stdlib) -> MUST NOT persist into stdlib pack
        macro workspace_only_macro
          def ws_def; end
        end

        class Holder
          uses_type_meta
          uses_path_read
          broken_syntax
          outer_with_nested
          generated_macro
        end
        CR
    })
    ExpansionCacheSpecHelper.write_files(project_root, {
      "shard.yml"   => "name: app\ntargets:\n  app:\n    main: src/main.cr\n",
      "src/main.cr" => "class App\n  workspace_only_macro\nend\n",
    })

    # Cold run
    idx1, _ = ExpansionCacheSpecHelper.make_index(project_root, stdlib, cache_dir)
    map1 = idx1.def_map
    idx1.flush_expansion_cache

    holder1 = map1.lookup_path("Holder").not_nil!
    map1.lookup_member(holder1, "owner_name").size.should eq 1
    map1.lookup_member(holder1, "the_val").size.should eq 1
    map1.lookup_member(holder1, "nested_def").size.should eq 1
    map1.lookup_member(holder1, "from_generated").size.should eq 1
    app1 = map1.lookup_path("App").not_nil!
    map1.lookup_member(app1, "ws_def").size.should eq 1

    # Inspect the persisted expansion pack directly!
    packs = ExpansionCacheSpecHelper.expansion_packs(cache_dir)
    packs.size.should eq 1
    persisted = ClearLS::Cache::Pack.read_expansions(packs[0])

    # ONLY `outer_with_nested` (depth 0, pure, source macro, both files in stdlib) should be persisted!
    persisted.size.should eq 1
    only_key, only_variants = persisted.first
    only_key.macro_path.should eq "exclusions.cr"
    only_key.call_path.should eq "exclusions.cr"
    only_variants.size.should eq 1
    only_variants[0].text.should contain("inner_nested")
    only_variants[0].text.should contain("macro generated_macro")

    # Warm run in a fresh process:
    # - outer_with_nested hits persistent cache (1 persistent hit)
    # - uses_type_meta, uses_path_read, broken_syntax, generated_macro, workspace_only_macro all miss (5 misses)
    idx2, _ = ExpansionCacheSpecHelper.make_index(project_root, stdlib, cache_dir)
    map2 = idx2.def_map
    idx2.expansion_cache.persistent_hits.should eq 1
    idx2.expansion_cache.misses.should eq 5

    holder2 = map2.lookup_path("Holder").not_nil!
    map2.lookup_member(holder2, "owner_name").size.should eq 1
    map2.lookup_member(holder2, "the_val").size.should eq 1
    map2.lookup_member(holder2, "nested_def").size.should eq 1
    map2.lookup_member(holder2, "from_generated").size.should eq 1
  ensure
    FileUtils.rm_rf(base) if base
  end
end
