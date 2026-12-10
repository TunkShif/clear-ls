require "../spec_helper"
require "file_utils"
require "../../src/clear_ls/semantics/def_map_builder"

include ClearLS
include ClearLS::Semantics

private def cache_key(n : Int32) : ExpansionCache::Key
  ExpansionCache::Key.new(
    FileId.new(1_u32),
    TextRange.new(0_u32, 1_u32),
    n.to_u64,
    FileId.new(1_u32),
    TextRange.new(n.to_u32, (n + 1).to_u32),
    n.to_u64,
    "Scope",
    0xFF_u8,
  )
end

private def cache_entry(text : String) : ExpansionCache::Entry
  ExpansionCache::Entry.new(text, nil, 0_u64, [] of HostRead)
end

private def cache_loader : Site -> Syntax::Node?
  ->(_s : Site) { nil.as(Syntax::Node?) }
end

private def build_in_memory(
  files : Hash(String, String),
  roots : Array(String),
  *,
  flags : Set(String) = Set(String).new,
  crystal_version : String? = "1.22.2",
  cache : ExpansionCache? = nil,
  stdlib_paths : Set(String) = Set(String).new,
) : {DefMap, DefMapBuilder, Hash(String, FileId)}
  parser = Syntax::Parser.new
  path_to_id = {} of String => FileId
  id_to_path = {} of FileId => String
  id_to_text = {} of FileId => String
  id_to_tree = {} of FileId => Items::ItemTree

  files.each do |path, src|
    id = FileId.new(path_to_id.size.to_u32)
    path_to_id[path] = id
    id_to_path[id] = path
    id_to_text[id] = src
    id_to_tree[id] = Items::Lower.lower(parser.parse(src))
  end

  resolve = ->(req : String, from_path : String) : Array(FileId) do
    dir = File.dirname(from_path)
    rel = req.ends_with?(".cr") ? req : "#{req}.cr"
    candidate = File.expand_path(rel, dir)
    if id = path_to_id[candidate]?
      [id]
    elsif id = path_to_id[rel]?
      [id]
    else
      [] of FileId
    end
  end

  builder = DefMapBuilder.new(
    flags: flags,
    crystal_version: crystal_version,
    cache: cache,
    file_tree: ->(id : FileId) { id_to_tree[id]? },
    file_path: ->(id : FileId) { id_to_path[id]? },
    file_text: ->(id : FileId) { id_to_text[id]? },
    resolve_require: resolve,
    stdlib_file: ->(id : FileId) { (p = id_to_path[id]?) ? stdlib_paths.includes?(p) : false },
  )
  map = builder.build(roots.map { |r| path_to_id[r] })
  {map, builder, path_to_id}
end

private def with_temp_project(files : Hash(String, String), &)
  root = File.tempname("clear-ls-dmb")
  files.each do |path, text|
    full = File.join(root, path)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, text)
  end
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

describe DefMapBuilder do
  describe "program-order walk" do
    it "visits requires at exact statement position" do
      files = {
        "/proj/a.cr" => <<-CR,
          macro define_class(name)
            class {{name}}
              def hello; 1; end
            end
          end
          CR
        "/proj/b.cr" => <<-CR,
          define_class BeforeReq
          require "./a"
          define_class AfterReq
          CR
      }
      map, _, _ = build_in_memory(files, ["/proj/b.cr"])
      map.lookup_path("BeforeReq").should be_nil
      after_id = map.lookup_path("AfterReq").not_nil!
      map.lookup_member(after_id, "hello").size.should eq 1
    end

    it "does not expand a macro called before its definition in the same file" do
      files = {
        "/proj/main.cr" => <<-CR,
          make_type EarlyType

          macro make_type(name)
            class {{name}}; end
          end

          make_type LateType
          CR
      }
      map, _, _ = build_in_memory(files, ["/proj/main.cr"])
      map.lookup_path("EarlyType").should be_nil
      map.lookup_path("LateType").should_not be_nil
    end

    it "exposes only declarations added so far to @type.methods and @type.constants" do
      files = {
        "/proj/main.cr" => <<-CR,
          macro snapshot(tag)
            {% for m in @type.methods %}
              def {{tag}}_saw_method_{{m.name}}; end
            {% end %}
            {% for c in @type.constants %}
              def {{tag}}_saw_const_{{c.downcase.id}}; end
            {% end %}
          end

          class Sample
            FIRST = 1
            def alpha; end

            snapshot early

            SECOND = 2
            def beta; end

            snapshot late
          end
          CR
      }
      map, _, _ = build_in_memory(files, ["/proj/main.cr"])
      sample = map.lookup_path("Sample").not_nil!

      map.lookup_member(sample, "early_saw_method_alpha").size.should eq 1
      map.lookup_member(sample, "early_saw_const_first").size.should eq 1
      map.lookup_member(sample, "early_saw_method_beta").should be_empty
      map.lookup_member(sample, "early_saw_const_second").should be_empty

      map.lookup_member(sample, "late_saw_method_alpha").size.should eq 1
      map.lookup_member(sample, "late_saw_method_beta").size.should eq 1
      map.lookup_member(sample, "late_saw_const_first").size.should eq 1
      map.lookup_member(sample, "late_saw_const_second").size.should eq 1
    end

    it "follows macro-generated requires in program order" do
      files = {
        "/proj/extra.cr" => "class FromMacroReq; end\n",
        "/proj/main.cr"  => <<-CR,
          macro load_extra
            require "./extra"
          end

          load_extra
          CR
      }
      map, builder, ids = build_in_memory(files, ["/proj/main.cr"])
      map.lookup_path("FromMacroReq").should_not be_nil
      builder.visited.includes?(ids["/proj/extra.cr"]).should be_true
    end
  end

  describe "DSL macro expansion and span mapping" do
    it "expands node MyNode do ... end with exact spans, docs, and mapped namespace_at" do
      src = <<-CR
        class BaseNode
          def base_helper : Int32
            42
          end
        end

        macro node(name, &block)
          class {{name}} < BaseNode
            def synthesized_tag : String
              {{name.stringify}}
            end

            {{yield}}
          end
        end

        node MyNode do
          # Comment before bar
          def bar; end

          # Greets the caller.
          def foo(x : Int32)
            base_helper + x
          end
        end
        CR
      map, _, ids = build_in_memory({"/proj/dsl.cr" => src}, ["/proj/dsl.cr"])
      fid = ids["/proj/dsl.cr"]

      base_id = map.lookup_path("BaseNode").not_nil!
      my_node_id = map.lookup_path("MyNode").not_nil!
      map.superclass(my_node_id).should eq base_id

      # `MyNode` name_range points directly to `MyNode` in the call.
      my_node_site = map[my_node_id].sites.first
      my_node_site.file.should eq fid
      my_node_site.item.origin.macro?.should be_true
      name_r = my_node_site.item.name_range
      src.byte_slice(name_r.start, name_r.size).should eq "MyNode"

      # `MyNode#foo` has exact source range and preserved doc comment.
      foo_site = map.lookup_member(my_node_id, "foo").first
      foo_site.file.should eq fid
      foo_site.item.exact_source?.should be_true
      foo_site.item.expansion.should be_nil
      foo_site.item.doc.should eq "Greets the caller."
      foo_text = src.byte_slice(foo_site.item.range.start, foo_site.item.range.size)
      foo_text.should start_with("def foo(x : Int32)")
      foo_text.should end_with("end")
      foo_name = src.byte_slice(foo_site.item.name_range.start, foo_site.item.name_range.size)
      foo_name.should eq "foo"

      # Synthesized method has an ExpansionStore back-reference.
      tag_site = map.lookup_member(my_node_id, "synthesized_tag").first
      tag_site.item.exact_source?.should be_false
      exp_id, raw_range = tag_site.item.expansion.not_nil!
      tag_node = map.expansions.node_at(exp_id, raw_range).not_nil!
      tag_node.kind.method_def?.should be_true
      tag_node.text.should contain("def synthesized_tag")

      # `namespace_at` inside `foo` resolves to `MyNode`; outside returns `PROGRAM`.
      inside_offset = src.byte_index("base_helper + x").not_nil!.to_u32
      map.namespace_at(fid, inside_offset).should eq my_node_id
      outside_offset = src.byte_index("macro node").not_nil!.to_u32
      map.namespace_at(fid, outside_offset).should eq DefMap::PROGRAM
    end

    it "applies macro-generated include inside a class body" do
      src = <<-CR
        module Extra
          def from_extra; end
        end

        macro add_extra
          include Extra
        end

        class Host
          add_extra
        end
        CR
      map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      host = map.lookup_path("Host").not_nil!
      extra = map.lookup_path("Extra").not_nil!
      map.includes(host).should eq [extra]
      map.lookup_member(host, "from_extra").size.should eq 1
    end
  end

  describe "nested macro expansion" do
    it "expands macro A calling macro B and composes spans back to the real file" do
      src = <<-CR
        macro inner(name, &block)
          class {{name}}
            {{yield}}
          end
        end

        macro outer(name, &block)
          inner {{name}} do
            {{yield}}
          end
        end

        outer Composed do
          def work
            123
          end
        end
        CR
      map, _, ids = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      fid = ids["/proj/main.cr"]

      composed_id = map.lookup_path("Composed").not_nil!
      name_r = map[composed_id].sites.first.item.name_range
      src.byte_slice(name_r.start, name_r.size).should eq "Composed"

      work_site = map.lookup_member(composed_id, "work").first
      work_site.file.should eq fid
      work_site.item.exact_source?.should be_true
      src.byte_slice(work_site.item.range.start, work_site.item.range.size).should start_with("def work")

      inside_offset = src.byte_index("123").not_nil!.to_u32
      map.namespace_at(fid, inside_offset).should eq composed_id
    end

    it "expands a macro that generates another macro and then calls it" do
      src = <<-CR
        macro make_macro(mname)
          macro {{mname}}(fname)
            def \\{{fname}}
              99
            end
          end
        end

        class Gen
          make_macro define_fn
          define_fn answer
        end
        CR
      map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      gen = map.lookup_path("Gen").not_nil!
      map.lookup_member(gen, "define_fn").any?(&.item.kind.macro?).should be_true
      map.lookup_member(gen, "answer").any?(&.item.kind.def?).should be_true
    end
  end

  describe "visibility and arity matching" do
    it "enforces file-private top-level macros and rejects private macros with explicit receiver" do
      files = {
        "/proj/defs.cr" => <<-CR,
          private macro secret_top(name)
            class {{name}}; end
          end

          module Box
            private macro hidden(name)
              def {{name}}; end
            end

            macro shown(name)
              def {{name}}; end
            end
          end

          secret_top SameFileVisible
          CR
        "/proj/use.cr" => <<-CR,
          require "./defs"
          secret_top CrossFileHidden

          class Target
            Box.hidden should_not_exist
            Box.shown should_exist
          end
          CR
      }
      map, _, _ = build_in_memory(files, ["/proj/use.cr"])
      map.lookup_path("SameFileVisible").should_not be_nil
      map.lookup_path("CrossFileHidden").should be_nil

      target = map.lookup_path("Target").not_nil!
      map.lookup_member(target, "should_not_exist").should be_empty
      map.lookup_member(target, "should_exist").size.should eq 1
    end

    it "matches macro overloads by arity while treating &block as optional" do
      src = <<-CR
        macro pick(a)
          def one_{{a}}; end
        end

        macro pick(a, b, &block)
          def two_{{a}}_{{b}}; end
        end

        class C
          pick x
          pick y, z
        end
        CR
      map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      c = map.lookup_path("C").not_nil!
      map.lookup_member(c, "one_x").size.should eq 1
      map.lookup_member(c, "two_y_z").size.should eq 1
    end

    it "searches public slots before the caller file's own private slots" do
      files = {
        "/proj/public.cr" => <<-CR,
          macro marker(x = 0)
            def public_{{x}}; end
          end
          private macro local_marker(x)
            def first_private_{{x}}; end
          end
          CR
        "/proj/private.cr" => <<-CR,
          require "./public"
          private macro marker(x)
            def shadow_{{x}}; end
          end
          private macro marker(x, y)
            def fallback_{{x}}_{{y}}; end
          end
          private macro local_marker(x)
            def second_private_{{x}}; end
          end
          marker(1)
          marker(2, 3)
          local_marker(4)
          CR
        "/proj/use.cr" => <<-CR,
          require "./private"
          marker
          marker(5)
          marker(6, 7)
          local_marker(8)
          CR
      }
      map, _, _ = build_in_memory(files, ["/proj/use.cr"])
      %w(public_0 public_1 public_5 fallback_2_3 second_private_4).each do |name|
        map.lookup_member(DefMap::PROGRAM, name).size.should eq 1
      end
      %w(shadow_1 fallback_6_7 first_private_4 second_private_8 first_private_8).each do |name|
        map.lookup_member(DefMap::PROGRAM, name).should be_empty
      end
    end

    it "skips a splat overload when a named argument targets its splat" do
      src = <<-CR
        macro pick(*items, **opts)
          def splat_{{items.size}}; end
        end
        macro pick(items)
          def regular_{{items}}; end
        end
        pick(items: 2)
        pick(1, other: 3)
        CR
      map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      map.lookup_member(DefMap::PROGRAM, "regular_2").size.should eq 1
      map.lookup_member(DefMap::PROGRAM, "splat_0").should be_empty
      map.lookup_member(DefMap::PROGRAM, "splat_1").size.should eq 1
    end

    it "rejects a named argument that repeats a positional parameter" do
      src = <<-CR
        macro m(x, **opts)
          def took_{{x.id}}; end
        end
        m(1, x: 2)
        m(1, y: 3)
        CR
      map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      map.lookup_member(DefMap::PROGRAM, "took_1").size.should eq 1
    end

    it "selects the first matching overload and replaces a same-signature slot" do
      src = <<-CR
        macro m(x = 1)
          def from_default; end
        end
        macro m(*xs)
          def from_splat; end
        end
        m(1)

        macro n(x = 1)
          def from_old; end
        end
        macro n(x)
          def from_new; end
        end
        n(1)

        macro p(*xs)
          def splat_first; end
        end
        macro p(x = 1)
          def default_second; end
        end
        p(1)

        macro q(x)
          def from_plain; end
        end
        macro q(x, &block)
          def from_block; end
        end
        q(1)
        CR
      map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      map.lookup_member(DefMap::PROGRAM, "from_default").size.should eq 1
      map.lookup_member(DefMap::PROGRAM, "from_splat").should be_empty
      map.lookup_member(DefMap::PROGRAM, "from_new").size.should eq 1
      map.lookup_member(DefMap::PROGRAM, "from_old").should be_empty
      map.lookup_member(DefMap::PROGRAM, "splat_first").size.should eq 1
      map.lookup_member(DefMap::PROGRAM, "default_second").should be_empty
      map.lookup_member(DefMap::PROGRAM, "from_block").size.should eq 1
      map.lookup_member(DefMap::PROGRAM, "from_plain").should be_empty
    end

    it "stops an explicit call on a nearer private macro instead of an ancestor" do
      src = <<-CR
        class Parent
          macro bar
            def from_parent; end
          end
          macro baz(*xs)
            def from_parent_splat; end
          end
        end
        class Foo < Parent
          private macro bar
            def from_private; end
          end
          macro baz(*xs)
            def from_public; end
          end
          private macro baz(x)
            def from_later_private; end
          end
        end
        class Early < Parent
          private macro baz(x)
            def from_early_private; end
          end
          macro baz(*xs)
            def from_early_public; end
          end
        end
        Foo.bar
        Foo.baz(1)
        Early.baz(1)
        CR
      map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      map.lookup_member(DefMap::PROGRAM, "from_parent").should be_empty
      map.lookup_member(DefMap::PROGRAM, "from_private").should be_empty
      map.lookup_member(DefMap::PROGRAM, "from_public").size.should eq 1
      map.lookup_member(DefMap::PROGRAM, "from_later_private").should be_empty
      map.lookup_member(DefMap::PROGRAM, "from_early_private").should be_empty
      map.lookup_member(DefMap::PROGRAM, "from_early_public").should be_empty
      map.lookup_member(DefMap::PROGRAM, "from_parent_splat").should be_empty
    end

    it "stops macro lookup at a nearer def self and not at an instance def" do
      src = <<-CR
        class Parent
          macro foo
            def from_macro; end
          end
        end
        class Child < Parent
          def self.foo
            1
          end
          foo
        end
        class Child2 < Parent
          def foo
            1
          end
          foo
        end
        class Child3 < Parent
          def self.foo
            1
          end
        end
        class Child4 < Parent
          def foo
            1
          end
        end
        class Same
          macro bar
            def from_same; end
          end
          def self.bar
            1
          end
          bar
        end
        Child3.foo
        Child4.foo
        CR
      map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      map.lookup_member(map.lookup_path("Child").not_nil!, "from_macro").should be_empty
      map.lookup_member(map.lookup_path("Child2").not_nil!, "from_macro").size.should eq 1
      map.lookup_member(DefMap::PROGRAM, "from_macro").size.should eq 1
      map.lookup_member(map.lookup_path("Same").not_nil!, "from_same").size.should eq 1
    end
  end

  describe "Level 2 fast-path and shadowing" do
    it "keeps Level 2 fast-path for stdlib getter without running the expander" do
      files = {
        "/stdlib/object.cr" => <<-CR,
          class Object
            macro getter(*names)
              {% for n in names %}
                def from_stdlib_macro_{{n}}; end
              {% end %}
            end
          end
          class Reference < Object; end
          CR
        "/proj/main.cr" => <<-CR,
          require "/stdlib/object"
          class User
            getter name : String
          end
          CR
      }
      map, builder, _ = build_in_memory(
        files,
        ["/proj/main.cr"],
        stdlib_paths: Set{"/stdlib/object.cr"},
      )
      builder.expansion_count.should eq 0
      user = map.lookup_path("User").not_nil!
      map.lookup_member(user, "name").size.should eq 1
      map.lookup_member(user, "from_stdlib_macro_name").should be_empty
    end

    it "shadows Level 2 getter and record when a user defines them" do
      files = {
        "/stdlib/object.cr" => <<-CR,
          class Object
            macro getter(*names)
            end
          end
          class Reference < Object; end
          macro record(name, *props)
          end
          CR
        "/proj/main.cr" => <<-CR,
          require "/stdlib/object"

          class Custom
            macro getter(name)
              def custom_{{name}}; end
            end

            getter value
          end

          # Same signature as the stdlib `record`, so it replaces that slot.
          # A different arity would be a later overload and would not run.
          macro record(name, *props)
            class CustomRecord_{{name}}; end
          end

          record Entry
          CR
      }
      map, builder, _ = build_in_memory(
        files,
        ["/proj/main.cr"],
        stdlib_paths: Set{"/stdlib/object.cr"},
      )
      builder.expansion_count.should eq 2

      custom = map.lookup_path("Custom").not_nil!
      map.lookup_member(custom, "custom_value").size.should eq 1
      map.lookup_member(custom, "value").should be_empty

      map.lookup_path("CustomRecord_Entry").should_not be_nil
      map.lookup_path("Entry").should be_nil
    end
  end

  describe "fail-closed behavior" do
    it "leaves DefMap intact when a macro raises or produces invalid syntax" do
      src = <<-CR
        macro fail_raise
          {% raise "boom" %}
        end

        macro bad_syntax
          {{ "class (((".id }}
        end

        class Before; end
        fail_raise
        bad_syntax
        class After
          def ok; 1; end
        end
        CR
      map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      map.lookup_path("Before").should_not be_nil
      after = map.lookup_path("After").not_nil!
      map.lookup_member(after, "ok").size.should eq 1
    end
  end

  describe ExpansionCache do
    it "reuses cached expansions across rebuilds and invalidates when reflection inputs change" do
      cache = ExpansionCache.new
      base_files = {
        "/proj/main.cr" => <<-CR,
          macro mirror_consts
            {% for c in @type.constants %}
              def get_{{c.downcase.id}}; end
            {% end %}
          end

          class Box
            ALPHA = 1
            mirror_consts
          end
          CR
      }

      map1, _, _ = build_in_memory(base_files, ["/proj/main.cr"], cache: cache)
      cache.misses.should eq 1
      cache.hits.should eq 0
      map1.lookup_member(map1.lookup_path("Box").not_nil!, "get_alpha").size.should eq 1

      # Second identical build hits the cache without running the expander.
      map2, _, _ = build_in_memory(base_files, ["/proj/main.cr"], cache: cache)
      cache.hits.should eq 1
      cache.misses.should eq 1
      map2.lookup_member(map2.lookup_path("Box").not_nil!, "get_alpha").size.should eq 1

      # Change reflected constant BEFORE the call (keep call range identical by
      # keeping byte length identical, so cache key matches and HostRead invalidates!).
      # Actually test with a separate file so `/proj/main.cr` call_range & text_hash are 100% unchanged!
      split_cache = ExpansionCache.new
      files_v1 = {
        "/proj/consts.cr" => "class Box\n  ALPHA = 1\nend\n",
        "/proj/main.cr"   => <<-CR,
          require "./consts"
          macro mirror_consts
            {% for c in @type.constants %}
              def get_{{c.downcase.id}}; end
            {% end %}
          end
          class Box
            mirror_consts
          end
          CR
      }
      m1, _, _ = build_in_memory(files_v1, ["/proj/main.cr"], cache: split_cache)
      split_cache.misses.should eq 1
      split_cache.hits.should eq 0
      m1.lookup_member(m1.lookup_path("Box").not_nil!, "get_alpha").size.should eq 1
      m1.lookup_member(m1.lookup_path("Box").not_nil!, "get_beta").should be_empty

      # Same files -> hit!
      build_in_memory(files_v1, ["/proj/main.cr"], cache: split_cache)
      split_cache.hits.should eq 1

      # Add BETA to consts.cr -> main.cr key is identical, but TypeMetaRead fails!
      files_v2 = files_v1.merge({"/proj/consts.cr" => "class Box\n  ALPHA = 1\n  BETA = 2\nend\n"})
      m3, _, _ = build_in_memory(files_v2, ["/proj/main.cr"], cache: split_cache)
      split_cache.misses.should eq 2
      split_cache.hits.should eq 1
      box3 = m3.lookup_path("Box").not_nil!
      m3.lookup_member(box3, "get_alpha").size.should eq 1
      m3.lookup_member(box3, "get_beta").size.should eq 1
    end

    it "evicts least recently used entries when exceeding max_entries" do
      cache = ExpansionCache.new(max_entries: 1)
      src = <<-CR
        macro gen(n)
          def fn_{{n}}; end
        end

        class C
          gen a
          gen b
        end
        CR
      build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], cache: cache)
      cache.size.should eq 1
    end

    it "evicts by byte budget and skips an entry larger than the budget" do
      ExpansionCache::MAX_ENTRIES.should eq 16_384
      ExpansionCache::MAX_BYTES.should eq 64 * 1024 * 1024
      cache = ExpansionCache.new(max_entries: 10, max_bytes: 100)
      k1 = cache_key(1)
      k2 = cache_key(2)
      k3 = cache_key(3)
      cache.store(k1, cache_entry("a" * 60))
      cache.total_bytes.should eq 60
      cache.store(k2, cache_entry("b" * 60))
      cache.size.should eq 1
      cache.total_bytes.should eq 60
      cache.lookup(k1, DefMap.new, Set(String).new, nil, cache_loader).should be_nil
      cache.lookup(k2, DefMap.new, Set(String).new, nil, cache_loader).should_not be_nil

      cache.store(k3, cache_entry("c" * 150))
      cache.size.should eq 1
      cache.total_bytes.should eq 60

      cache.store(k2, cache_entry("d" * 30))
      cache.total_bytes.should eq 30
      cache.store(k1, cache_entry("e" * 40))
      cache.size.should eq 2
      cache.total_bytes.should eq 70

      cache.clear
      cache.size.should eq 0
      cache.total_bytes.should eq 0
    end

    it "drops byte accounting when a cached read no longer matches" do
      cache = ExpansionCache.new(max_entries: 4, max_bytes: 1000)
      key = cache_key(7)
      reads = [] of HostRead
      reads << TypeMetaRead.new("", false, "to_s", nil, 1_u64)
      cache.store(key, ExpansionCache::Entry.new("abcde", nil, 0_u64, reads))
      cache.total_bytes.should be > 5
      cache.lookup(key, DefMap.new, Set(String).new, nil, cache_loader).should be_nil
      cache.size.should eq 0
      cache.total_bytes.should eq 0
    end

    it "charges the byte budget for span segments, reads, and nested lowered declarations" do
      range = TextRange.new(0_u32, 1_u32)
      file = FileId.new(0_u32)
      spans = Macros::SpanMap.new(file, range, [
        Macros::SpanSegment.new(0_u32, 1_u32, file, 0_u32, 1_u32, Macros::SpanKind::Exact),
      ])
      reads = [FlagRead.new("demo", false).as(HostRead)]
      parser = Syntax::Parser.new
      tree = Items::Lower.lower(parser.parse("class C; end"))
      nested = Items::Lower.lower(parser.parse("class C\n  def inner; end\nend"))
      populated = Items::Lower.lower(parser.parse(<<-CR))
        class C
          def inner; end
          extend Extra
          call_macro 1
          {{ "def generated; end".id }}
        end
        CR
      entries = [
        ExpansionCache::Entry.new("x", spans, 0_u64, [] of HostRead),
        ExpansionCache::Entry.new("x", nil, 0_u64, reads),
        ExpansionCache::Entry.new("x", nil, 0_u64, [] of HostRead, raw_tree: tree),
        ExpansionCache::Entry.new("x", nil, 0_u64, [] of HostRead, raw_tree: nested),
        ExpansionCache::Entry.new("x", nil, 0_u64, [] of HostRead, raw_tree: populated),
      ]
      weights = entries.map do |entry|
        cache = ExpansionCache.new
        cache.store(cache_key(1), entry)
        cache.total_bytes.should be > 1
        cache.total_bytes
      end
      weights[3].should be > weights[2]
      weights[4].should be > weights[3]

      cache = ExpansionCache.new(max_bytes: weights[4].to_i)
      cache.store(cache_key(1), entries[0])
      cache.store(cache_key(2), entries[4])
      cache.lookup(cache_key(1), DefMap.new, Set(String).new, nil, cache_loader).should be_nil
      cache.total_bytes.should eq weights[4]
      cache.size.should eq 1
    end

    it "invalidates a cached expansion when a generic parameter is renamed" do
      cache = ExpansionCache.new
      src_t = <<-CR
        class Box(T)
        end

        macro path_tag
          {% if Box.stringify == "Box(T)" %}
            def path_t; end
          {% elsif Box.stringify == "Box(U)" %}
            def path_u; end
          {% end %}
        end

        class Child < Box(T)
          macro meta_tag
            {% s = @type.superclass.stringify %}
            {% a = @type.ancestors.first.stringify %}
            {% if s == "Box(T)" && a == "Box(T)" %}
              def meta_t; end
            {% elsif s == "Box(U)" && a == "Box(U)" %}
              def meta_u; end
            {% end %}
          end
          meta_tag
          path_tag
        end

        class Holder
          class Box(T)
          end
          macro const_tag
            {% c = @type.constant(:Box).stringify %}
            {% if c == "Holder::Box(T)" %}
              def const_t; end
            {% elsif c == "Holder::Box(U)" %}
              def const_u; end
            {% end %}
          end
          const_tag
        end
        CR
      src_u = src_t.gsub("class Box(T)", "class Box(U)")
      files = {"/proj/main.cr" => src_t}
      m1, _, _ = build_in_memory(files, ["/proj/main.cr"], cache: cache)
      misses = cache.misses
      misses.should be > 0
      cache.hits.should eq 0
      child = m1.lookup_path("Child").not_nil!
      holder = m1.lookup_path("Holder").not_nil!
      m1.lookup_member(child, "path_t").size.should eq 1
      m1.lookup_member(child, "meta_t").size.should eq 1
      m1.lookup_member(holder, "const_t").size.should eq 1

      build_in_memory(files, ["/proj/main.cr"], cache: cache)
      cache.hits.should eq misses

      m3, _, _ = build_in_memory({"/proj/main.cr" => src_u}, ["/proj/main.cr"], cache: cache)
      cache.misses.should eq misses * 2
      child3 = m3.lookup_path("Child").not_nil!
      holder3 = m3.lookup_path("Holder").not_nil!
      m3.lookup_member(child3, "path_u").size.should eq 1
      m3.lookup_member(child3, "path_t").should be_empty
      m3.lookup_member(child3, "meta_u").size.should eq 1
      m3.lookup_member(child3, "meta_t").should be_empty
      m3.lookup_member(holder3, "const_u").size.should eq 1
      m3.lookup_member(holder3, "const_t").should be_empty
    end

    it "hits the cache when an earlier class shifts TypeIds and does not mutate the cached tree" do
      cache = ExpansionCache.new
      early = "/proj/early.cr"
      main = "/proj/main.cr"
      main_src = <<-CR
        require "./early"

        macro wrap(&block)
          {{yield}}
        end

        macro outer
          inner
        end

        macro inner
          def nested_ok; end
        end

        class Box
          wrap do
            def foo
              1
            end
          end
          outer
        end
        CR
      files = {
        early => "class Early\nend\n",
        main  => main_src,
      }
      m1, _, _ = build_in_memory(files, [main], cache: cache)
      misses = cache.misses
      misses.should be > 0
      cache.hits.should eq 0
      box1 = m1.lookup_path("Box").not_nil!
      foo1 = m1.lookup_member(box1, "foo").first
      foo1.item.exact_source?.should be_true
      slice = main_src.byte_slice(foo1.item.range.start, foo1.item.range.size)
      slice.should start_with("def foo")
      m1.lookup_member(box1, "nested_ok").size.should eq 1
      id1 = box1.value

      m2, _, _ = build_in_memory(files, [main], cache: cache)
      cache.hits.should eq misses
      cache.misses.should eq misses
      box2 = m2.lookup_path("Box").not_nil!
      foo2 = m2.lookup_member(box2, "foo").first
      main_src.byte_slice(foo2.item.range.start, foo2.item.range.size).should eq slice
      m2.lookup_member(box2, "nested_ok").size.should eq 1

      shifted = {
        early => "class Ahead\nend\nclass Early\nend\n",
        main  => main_src,
      }
      m3, _, _ = build_in_memory(shifted, [main], cache: cache)
      cache.misses.should eq misses
      cache.hits.should eq misses * 2
      box3 = m3.lookup_path("Box").not_nil!
      box3.value.should_not eq id1
      m3.lookup_path("Ahead").should_not be_nil
      foo3 = m3.lookup_member(box3, "foo").first
      foo3.item.exact_source?.should be_true
      main_src.byte_slice(foo3.item.range.start, foo3.item.range.size).should eq slice
      m3.lookup_member(box3, "nested_ok").size.should eq 1
    end

    it "resolves type_id_by_full_name without following aliases" do
      src = <<-CR
        class Target
        end
        alias Alias = Target
        class Outer
          class Inner
          end
        end
        CR
      map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      DeclHost.type_id_by_full_name(map, "").should eq DefMap::PROGRAM
      DeclHost.type_id_by_full_name(map, "Target").should eq map.lookup_path_raw("Target")
      alias_id = DeclHost.type_id_by_full_name(map, "Alias").not_nil!
      map[alias_id].kind.alias?.should be_true
      map.lookup_path("Alias").should eq map.lookup_path("Target")
      alias_id.should_not eq map.lookup_path("Target")
      DeclHost.type_id_by_full_name(map, "Outer::Inner").should eq map.lookup_path("Outer::Inner")
      DeclHost.type_id_by_full_name(map, "Missing").should be_nil
      DeclHost.type_id_by_full_name(map, "Outer::NoSuch").should be_nil
    end
  end

  describe "Workspace::Index#update early cutoff" do
    it "refreshes later reflection after editing or moving an exact-source yielded def" do
      initial = <<-CR
        macro dsl(&block)
          {{yield}}
        end

        macro reflect_body
          {% for m in @type.methods %}
            {% if m.name.stringify == "hello" %}
              def saw_{{m.body.id}}; end
            {% end %}
          {% end %}
        end

        class Box
          dsl do
            def hello; 1; end
          end
          reflect_body
        end
        CR
      with_temp_project({
        "shard.yml"  => "name: reflect_dsl\ntargets:\n  reflect_dsl:\n    main: src/app.cr\n",
        "src/app.cr" => initial,
      }) do |root|
        vfs = VFS.new
        proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
        idx = Workspace::Index.new(proj, vfs)
        idx.load(workers: 1)
        uri = VFS.uri_for(File.join(root, "src/app.cr"))
        state = vfs.open(uri, initial, 1)
        idx.update(state).should be_false
        map = idx.def_map
        box = map.lookup_path("Box").not_nil!
        hello = map.lookup_member(box, "hello").first.item
        hello.exact_source?.should be_true
        map.reflected_def_bodies[state.id].has_key?(hello.range).should be_true
        map.expansions.for_file(state.id).find! { |exp| exp.macro_name == "dsl" }.pure?.should be_true
        map.lookup_member(box, "saw_1").size.should eq 1

        edited = initial.sub("hello; 1", "hello; 222")
        state = vfs.change(uri, 2, [{nil, nil, edited}], PositionEncoding::UTF16)
        idx.update(state).should be_true
        rebuilt = idx.def_map
        idx.rebuilds.should eq 2
        box = rebuilt.lookup_path("Box").not_nil!
        rebuilt.lookup_member(box, "saw_1").should be_empty
        rebuilt.lookup_member(box, "saw_222").size.should eq 1

        # The yielded def is absent from both file item trees. A prefix edit
        # changes neither the declarations nor the macro call's text hash.
        before_move = rebuilt.lookup_member(box, "hello").first.item.range
        prefix = "# move the call\n"
        state = vfs.change(uri, 3, [{nil, nil, prefix + edited}], PositionEncoding::UTF16)
        idx.update(state).should be_true
        moved = idx.def_map
        idx.rebuilds.should eq 3
        box = moved.lookup_path("Box").not_nil!
        new_range = moved.lookup_member(box, "hello").first.item.range
        new_range.start.should eq before_move.start + prefix.bytesize
        moved.reflected_def_bodies[state.id].has_key?(new_range).should be_true
        moved.lookup_member(box, "saw_222").size.should eq 1
      end
    end

    it "updates DSL block body edits in place with 0 rebuilds and rebuilds on new declarations" do
      initial = <<-CR
        class BaseNode
          def base_helper; 1; end
        end

        module Tail
          macro included
            def from_tail; end
          end
        end

        macro node(name, &block)
          class {{name}} < BaseNode
            def generated_id : Int32
              0
            end
            {{yield}}
          end
        end

        def preamble
          1
        end

        node MyNode do
          def foo
            1
          end
        end

        class After
          include Tail
        end
        CR

      with_temp_project({
        "shard.yml"  => "name: dsl_app\ntargets:\n  dsl_app:\n    main: src/app.cr\n",
        "src/app.cr" => initial,
      }) do |root|
        vfs = VFS.new
        proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
        idx = Workspace::Index.new(proj, vfs)
        idx.load(workers: 1)

        map = idx.def_map
        idx.rebuilds.should eq 1

        app_path = File.join(root, "src/app.cr")
        uri = VFS.uri_for(app_path)
        state = vfs.open(uri, initial, 1)
        idx.update(state).should be_false
        idx.rebuilds.should eq 1

        my_node = map.lookup_path("MyNode").not_nil!
        foo_site = map.lookup_member(my_node, "foo").first
        old_foo_range = foo_site.item.range
        hook = map.expansions.for_file(state.id).find! { |exp| exp.macro_name == "included" }
        old_hook_range = hook.call_range

        # Edit 1: change body of `def foo` inside `node MyNode do ... end` (`1` -> `100 + 200`).
        lines = initial.lines
        foo_body_line = lines.index("    1").not_nil!
        edit1 = vfs.change(
          uri,
          2,
          [{LineCol.new(foo_body_line.to_u32, 4_u32), LineCol.new(foo_body_line.to_u32, 5_u32), "100 + 200"}],
          PositionEncoding::UTF16,
        )
        idx.update(edit1).should be_false
        idx.def_map.should be map
        idx.rebuilds.should eq 1
        new_include = Items::Lower.lower(edit1.tree).items.find! { |item| item.name == "After" }.mixins.first.range
        new_include.start.should eq old_hook_range.start + 8_u32
        hook.call_range.should eq new_include
        hook.span_map.call_range.should eq new_include
        hook.root_items.first.range.should eq new_include

        # `foo`'s range grew by 8 bytes ("100 + 200".size - "1".size) and `namespace_at` stays `MyNode`.
        new_foo_range = map.lookup_member(my_node, "foo").first.item.range
        new_foo_range.start.should eq old_foo_range.start
        new_foo_range.end.should eq old_foo_range.end + 8_u32
        expr_offset = edit1.text.byte_index("100 + 200").not_nil!.to_u32
        map.namespace_at(state.id, expr_offset).should eq my_node

        # Edit 2: body edit BEFORE `node MyNode` (inside `def preamble`) shifts `node MyNode` down.
        preamble_line = edit1.text.lines.index("  1").not_nil!
        edit2 = vfs.change(
          uri,
          3,
          [{LineCol.new(preamble_line.to_u32, 2_u32), LineCol.new(preamble_line.to_u32, 3_u32), "12345"}],
          PositionEncoding::UTF16,
        )
        idx.update(edit2).should be_false
        idx.rebuilds.should eq 1
        shifted_foo_range = map.lookup_member(my_node, "foo").first.item.range
        shifted_foo_range.start.should eq new_foo_range.start + 4_u32
        shifted_foo_range.end.should eq new_foo_range.end + 4_u32
        expr_offset2 = edit2.text.byte_index("100 + 200").not_nil!.to_u32
        map.namespace_at(state.id, expr_offset2).should eq my_node

        # Edit 3: second consecutive body edit inside `def foo` after the shift still hits early cutoff!
        edit2_foo_line = edit2.text.lines.index("    100 + 200").not_nil!
        edit3 = vfs.change(
          uri,
          4,
          [{LineCol.new(edit2_foo_line.to_u32, 4_u32), LineCol.new(edit2_foo_line.to_u32, 13_u32), "999"}],
          PositionEncoding::UTF16,
        )
        idx.update(edit3).should be_false
        idx.rebuilds.should eq 1
        expr_offset3 = edit3.text.byte_index("999").not_nil!.to_u32
        map.namespace_at(state.id, expr_offset3).should eq my_node

        # Edit 4: add `def bar; 2; end` inside `node MyNode do ... end` -> triggers rebuild!
        edit3_end_line = edit3.text.lines.index("node MyNode do").not_nil! + 4
        edit4 = vfs.change(
          uri,
          5,
          [{LineCol.new(edit3_end_line.to_u32, 0_u32), LineCol.new(edit3_end_line.to_u32, 0_u32), "  def bar; 2; end\n"}],
          PositionEncoding::UTF16,
        )
        idx.update(edit4).should be_true
        map2 = idx.def_map
        idx.rebuilds.should eq 2
        my_node2 = map2.lookup_path("MyNode").not_nil!
        map2.lookup_member(my_node2, "foo").size.should eq 1
        map2.lookup_member(my_node2, "bar").size.should eq 1
      end
    end
  end

  describe "macro body invalidation" do
    it "rebuilds DefMap when only a macro body or a hook body changes" do
      initial = <<-CR
        macro make
          def alpha; end
        end
        make

        module M
          macro included
            def hook_alpha; end
          end
        end
        class C
          include M
        end
        CR
      with_temp_project({
        "shard.yml"  => "name: body\ntargets:\n  body:\n    main: src/app.cr\n",
        "src/app.cr" => initial,
      }) do |root|
        vfs = VFS.new
        proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
        idx = Workspace::Index.new(proj, vfs)
        idx.load(workers: 1)
        map = idx.def_map
        idx.rebuilds.should eq 1
        map.lookup_member(DefMap::PROGRAM, "alpha").size.should eq 1
        c = map.lookup_path("C").not_nil!
        map.lookup_member(c, "hook_alpha").size.should eq 1

        uri = VFS.uri_for(File.join(root, "src/app.cr"))
        state = vfs.open(uri, initial, 1)
        idx.update(state).should be_false

        alpha_line = initial.lines.index { |l| l.includes?("def alpha") }.not_nil!
        alpha_col = initial.lines[alpha_line].byte_index("alpha").not_nil!
        edit_macro = vfs.change(
          uri, 2,
          [{LineCol.new(alpha_line.to_u32, alpha_col.to_u32), LineCol.new(alpha_line.to_u32, (alpha_col + 5).to_u32), "beta_"}],
          PositionEncoding::UTF16,
        )
        idx.update(edit_macro).should be_true
        map2 = idx.def_map
        idx.rebuilds.should eq 2
        map2.lookup_member(DefMap::PROGRAM, "beta_").size.should eq 1
        map2.lookup_member(DefMap::PROGRAM, "alpha").should be_empty
        c2 = map2.lookup_path("C").not_nil!
        map2.lookup_member(c2, "hook_alpha").size.should eq 1

        hook_line = edit_macro.text.lines.index { |l| l.includes?("def hook_alpha") }.not_nil!
        hook_col = edit_macro.text.lines[hook_line].byte_index("hook_alpha").not_nil!
        edit_hook = vfs.change(
          uri, 3,
          [{LineCol.new(hook_line.to_u32, hook_col.to_u32), LineCol.new(hook_line.to_u32, (hook_col + "hook_alpha".size).to_u32), "hook_beta_"}],
          PositionEncoding::UTF16,
        )
        idx.update(edit_hook).should be_true
        map3 = idx.def_map
        idx.rebuilds.should eq 3
        c3 = map3.lookup_path("C").not_nil!
        map3.lookup_member(c3, "hook_beta_").size.should eq 1
        map3.lookup_member(c3, "hook_alpha").should be_empty
        map3.lookup_member(DefMap::PROGRAM, "beta_").size.should eq 1
      end
    end

    it "rebuilds when a reflected def body changes and skips an unreflected body edit" do
      initial = <<-CR
        class Host
          macro method_added(method)
            {% if method.body.stringify.includes?("MARKER") %}
              def saw_marker; end
            {% else %}
              def saw_plain; end
            {% end %}
          end
          def alpha
            1
          end
        end

        macro list_bodies
          {% for m in @type.methods %}
            {% if m.name.stringify == "alpha" && m.body.stringify.includes?("MARKER") %}
              def saw_methods; end
            {% end %}
          {% end %}
        end
        class Box
          def alpha
            1
          end
          list_bodies
        end

        class Quiet
          def beta
            1
          end
        end
        CR
      with_temp_project({
        "shard.yml"  => "name: reflect\ntargets:\n  reflect:\n    main: src/app.cr\n",
        "src/app.cr" => initial,
      }) do |root|
        vfs = VFS.new
        proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
        idx = Workspace::Index.new(proj, vfs)
        idx.load(workers: 1)
        map = idx.def_map
        idx.rebuilds.should eq 1
        host = map.lookup_path("Host").not_nil!
        box = map.lookup_path("Box").not_nil!
        quiet = map.lookup_path("Quiet").not_nil!
        map.lookup_member(host, "saw_plain").size.should eq 1
        map.lookup_member(host, "saw_marker").should be_empty
        map.lookup_member(box, "saw_methods").should be_empty

        uri = VFS.uri_for(File.join(root, "src/app.cr"))
        state = vfs.open(uri, initial, 1)
        idx.update(state).should be_false

        # Unreflected `Quiet#beta`: fingerprint is unchanged and nothing
        # reflected this body, so the DefMap stays.
        beta_line = initial.lines.index { |l| l.includes?("def beta") }.not_nil! + 1
        edit_quiet = vfs.change(
          uri, 2,
          [{LineCol.new(beta_line.to_u32, 4_u32), LineCol.new(beta_line.to_u32, 5_u32), "999"}],
          PositionEncoding::UTF16,
        )
        idx.update(edit_quiet).should be_false
        idx.def_map.should be map
        idx.rebuilds.should eq 1
        map.lookup_member(quiet, "beta").size.should eq 1

        # `Host#alpha` is loaded by `method_added`. Its body is reflected.
        host_alpha = edit_quiet.text.lines.index { |l| l.includes?("def alpha") }.not_nil! + 1
        edit_host = vfs.change(
          uri, 3,
          [{LineCol.new(host_alpha.to_u32, 4_u32), LineCol.new(host_alpha.to_u32, 5_u32), "MARKER"}],
          PositionEncoding::UTF16,
        )
        idx.update(edit_host).should be_true
        map2 = idx.def_map
        idx.rebuilds.should eq 2
        host2 = map2.lookup_path("Host").not_nil!
        map2.lookup_member(host2, "saw_marker").size.should eq 1
        map2.lookup_member(host2, "saw_plain").should be_empty

        # `Box#alpha` is loaded by `@type.methods`.
        box_alpha = edit_host.text.lines.rindex { |l| l.includes?("def alpha") }.not_nil! + 1
        edit_box = vfs.change(
          uri, 4,
          [{LineCol.new(box_alpha.to_u32, 4_u32), LineCol.new(box_alpha.to_u32, 5_u32), "MARKER"}],
          PositionEncoding::UTF16,
        )
        idx.update(edit_box).should be_true
        map3 = idx.def_map
        idx.rebuilds.should eq 3
        box3 = map3.lookup_path("Box").not_nil!
        map3.lookup_member(box3, "saw_methods").size.should eq 1
      end
    end
  end

  describe "qualified macro calls" do
    it "evaluates Sub.build in Sub and installs the declarations into Caller" do
      src = <<-CR
        module Base
          CONST = :in_base
          macro build
            def where
              {{CONST}}
            end
            def type_name
              {{@type}}
            end
          end
        end

        class Sub
          include Base
          CONST = :in_sub
        end

        class Caller
          CONST = :in_caller
          Sub.build
        end
        CR
      path = "/proj/main.cr"
      map, _, ids = build_in_memory({path => src}, [path])
      caller_id = map.lookup_path("Caller").not_nil!
      sub_id = map.lookup_path("Sub").not_nil!
      map.lookup_member(caller_id, "where").size.should eq 1
      map.lookup_member(caller_id, "type_name").size.should eq 1
      map.lookup_member(sub_id, "where").should be_empty
      map.lookup_member(sub_id, "type_name").should be_empty

      exp = map.expansions.for_file(ids[path]).find { |e| e.macro_name == "build" }.not_nil!
      exp.text.should contain(":in_sub")
      exp.text.should contain("Sub")
      exp.text.should_not contain(":in_base")
      exp.text.should_not contain(":in_caller")
      exp.eval_scope.should eq sub_id
    end
  end

  describe "expansion type-body lowering" do
    it "keeps ivars, assigned origins, forward_missing_to, and enum members from a macro" do
      src = <<-CR
        macro gen
          @x : Int32 = 1
          @@c : String
          def f
            @y = 2
          end
          def initialize(@z : Bool)
          end
          forward_missing_to @inner
          getter name : String
        end

        class Host
          gen
        end

        enum Color
          macro mems
            Red
          end
          mems
        end
        CR
      map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      host = map.lookup_path("Host").not_nil!
      map.lookup_member(host, "@x").first.item.detail.should eq "Int32"
      map.lookup_member(host, "@@c").first.item.kind.class_var?.should be_true
      map.lookup_member(host, "@@c").first.item.detail.should eq "String"
      y = map.lookup_member(host, "@y").first.item
      y.origin.assigned?.should be_true
      y.detail.should eq "2"
      z = map.lookup_member(host, "@z").first.item
      z.origin.param?.should be_true
      z.detail.should eq ": Bool"
      missing = map.lookup_member(host, "method_missing").first.item
      missing.kind.macro?.should be_true
      missing.detail.should eq "@inner"
      map.lookup_member(host, "@name").size.should eq 1
      color = map.lookup_path("Color").not_nil!
      map.lookup_member(color, "Red").size.should eq 1
    end
  end
end

describe "call-site metadata" do
  it "propagates private, annotations, and doc onto root generated items" do
    src = <<-CR
      annotation Outer
      end
      annotation Inner
      end

      macro gen
        {% verbatim do %}
          # Kept.
          def with_doc
            1
          end
        {% end %}
        @[Inner]
        def marked
          1
        end
        def plain
          1
        end
        private def stays
          2
        end
      end

      # Outer doc.
      @[Outer]
      private gen()

      # Inline doc.
      @[Outer]
      {% if true %}
        def from_inline
          1
        end
      {% end %}
      CR
    map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    prog = map[DefMap::PROGRAM]

    with_doc = prog.members["with_doc"].first.item
    with_doc.visibility.private?.should be_true
    with_doc.doc.should eq "Kept."
    with_doc.annotations.should eq ["Outer"]

    marked = prog.members["marked"].first.item
    marked.visibility.private?.should be_true
    marked.annotations.should eq ["Inner"]

    plain = prog.members["plain"].first.item
    plain.visibility.private?.should be_true
    plain.doc.should be_nil
    plain.annotations.should be_empty

    stays = prog.members["stays"].first.item
    stays.visibility.private?.should be_true
    stays.doc.should be_nil
    stays.annotations.should be_empty

    from_inline = prog.members["from_inline"].first.item
    from_inline.visibility.public?.should be_true
    from_inline.doc.should eq "Inline doc."
    from_inline.annotations.should eq ["Outer"]
  end

  it "forwards metadata to the first nested expansion and only its first declaration" do
    src = <<-CR
      annotation MyAnn
      end

      macro inner
        def made; end
        def second; end
      end

      macro outer
        inner
        def third; end
      end

      # For made only.
      @[MyAnn]
      private outer
      CR
    map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    made = map.program.members["made"].first.item
    made.visibility.private?.should be_true
    made.annotations.should eq ["MyAnn"]
    made.doc.should eq "For made only."
    %w(second third).each do |name|
      item = map.program.members[name].first.item
      item.visibility.private?.should be_true
      item.annotations.should be_empty
      item.doc.should be_nil
    end
  end

  it "forwards pending metadata through a generated inline macro" do
    src = <<-CR
      annotation MyAnn
      end

      macro outer
        {% verbatim do %}
          {% begin %}
            def from_inline; end
          {% end %}
          def after_inline; end
        {% end %}
      end

      @[MyAnn]
      private outer
      CR
    map, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    first = map.program.members["from_inline"].first.item
    first.visibility.private?.should be_true
    first.annotations.should eq ["MyAnn"]
    after = map.program.members["after_inline"].first.item
    after.visibility.private?.should be_true
    after.annotations.should be_empty
  end
end

describe "reflected def range remap" do
  it "keeps a reflected def tracked after a positions-only move so a later body edit rebuilds" do
    initial = <<-CR
      class Host
        macro method_added(method)
          {% if method.body.stringify.includes?("MARKER") %}
            def saw_marker; end
          {% else %}
            def saw_plain; end
          {% end %}
        end
        def alpha
          1
        end
      end
      CR
    with_temp_project({
      "shard.yml"  => "name: reflect\ntargets:\n  reflect:\n    main: src/app.cr\n",
      "src/app.cr" => initial,
    }) do |root|
      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      idx = Workspace::Index.new(proj, vfs)
      idx.load(workers: 1)
      map = idx.def_map
      idx.rebuilds.should eq 1
      uri = VFS.uri_for(File.join(root, "src/app.cr"))
      state = vfs.open(uri, initial, 1)
      idx.update(state).should be_false

      edit_pad = vfs.change(
        uri, 2,
        [{LineCol.new(0_u32, 0_u32), LineCol.new(0_u32, 0_u32), "\n"}],
        PositionEncoding::UTF16,
      )
      idx.update(edit_pad).should be_false
      idx.def_map.should be map
      host = map.lookup_path("Host").not_nil!
      alpha = map.lookup_member(host, "alpha").first
      bodies = map.reflected_def_bodies[state.id]?
      bodies.should_not be_nil
      bodies.not_nil!.has_key?(alpha.item.range).should be_true

      body_line = edit_pad.text.lines.index { |l| l.strip == "1" }.not_nil!
      col = edit_pad.text.lines[body_line].byte_index("1").not_nil!
      edit_body = vfs.change(
        uri, 3,
        [{LineCol.new(body_line.to_u32, col.to_u32), LineCol.new(body_line.to_u32, (col + 1).to_u32), "MARKER"}],
        PositionEncoding::UTF16,
      )
      idx.update(edit_body).should be_true
      map2 = idx.def_map
      idx.rebuilds.should eq 2
      host2 = map2.lookup_path("Host").not_nil!
      map2.lookup_member(host2, "saw_marker").size.should eq 1
      map2.lookup_member(host2, "saw_plain").should be_empty
    end
  end
end
