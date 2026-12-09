require "../spec_helper"
require "file_utils"
require "../../src/clear_ls/semantics/def_map_builder"

include ClearLS
include ClearLS::Semantics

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

          macro record(name)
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
  end

  describe "Workspace::Index#update early cutoff" do
    it "updates DSL block body edits in place with 0 rebuilds and rebuilds on new declarations" do
      initial = <<-CR
        class BaseNode
          def base_helper; 1; end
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

        # Edit 1: change body of `def foo` inside `node MyNode do ... end` (`1` -> `100 + 200`).
        # Line 19 (0-indexed) has `    1`.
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
        edit3_end_line = edit3.text.lines.size - 1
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
end
