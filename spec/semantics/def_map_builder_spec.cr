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
  max_expansions : Int32 = DefMapBuilder::MAX_EXPANSIONS,
  max_finished_hooks : Int32 = DefMapBuilder::MAX_FINISHED_HOOKS,
  max_finished_expansions : Int32? = nil,
  max_nested_per_root : Int32 = DefMapBuilder::MAX_NESTED_PER_ROOT,
  max_expansion_bytes : Int64 = DefMapBuilder::MAX_EXPANSION_BYTES,
  max_expansion_time : Time::Span? = DefMapBuilder::MAX_EXPANSION_TIME,
  stdout_io : IO? = nil,
) : {DefMap, DefMapBuilder, Hash(String, FileId), Hash(FileId, Items::ItemTree)}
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
    max_expansions: max_expansions,
    max_finished_hooks: max_finished_hooks,
    max_finished_expansions: max_finished_expansions,
    max_nested_per_root: max_nested_per_root,
    max_expansion_bytes: max_expansion_bytes,
    max_expansion_time: max_expansion_time,
    stdout_io: stdout_io,
  )
  map = builder.build(roots.map { |r| path_to_id[r] })
  {map, builder, path_to_id, id_to_tree}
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

private def mem(map : DefMap, type_name : String, name : String) : Array(Site)
  id = map.lookup_path(type_name).not_nil!
  map[id].members[name]? || [] of Site
end

private def prog(map : DefMap, name : String) : Array(Site)
  map[DefMap::PROGRAM].members[name]? || [] of Site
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
      map, _, _, _ = build_in_memory(files, ["/proj/b.cr"])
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
      map, _, _, _ = build_in_memory(files, ["/proj/main.cr"])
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
      map, _, _, _ = build_in_memory(files, ["/proj/main.cr"])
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
      map, builder, ids, _ = build_in_memory(files, ["/proj/main.cr"])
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
      map, _, ids, _ = build_in_memory({"/proj/dsl.cr" => src}, ["/proj/dsl.cr"])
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
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
      map, _, ids, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
      map, _, _, _ = build_in_memory(files, ["/proj/use.cr"])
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
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
      map, _, _, _ = build_in_memory(files, ["/proj/use.cr"])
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
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      map.lookup_member(map.lookup_path("Child").not_nil!, "from_macro").should be_empty
      map.lookup_member(map.lookup_path("Child2").not_nil!, "from_macro").size.should eq 1
      map.lookup_member(DefMap::PROGRAM, "from_macro").size.should eq 1
      map.lookup_member(map.lookup_path("Same").not_nil!, "from_same").size.should eq 1
    end
  end

  describe "built-in fast path and shadowing" do
    it "keeps the built-in fast path for a stdlib getter without running the expander" do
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
      map, builder, _, _ = build_in_memory(
        files,
        ["/proj/main.cr"],
        stdlib_paths: Set{"/stdlib/object.cr"},
      )
      builder.expansion_count.should eq 0
      user = map.lookup_path("User").not_nil!
      map.lookup_member(user, "name").size.should eq 1
      map.lookup_member(user, "from_stdlib_macro_name").should be_empty
    end

    it "shadows built-in getter and record when a user defines them" do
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
      map, builder, _, _ = build_in_memory(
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

    it "expands stdlib record (plain and block) with single expansion and no built-in duplicates" do
      stdlib_record = <<-CR
        class Object
          macro getter(*names, &block)
            {% for name in names %}
              {% if name.is_a?(TypeDeclaration) %}
                {% var_name = name.var.id %}
                {% type = name.type %}
                {% if block %}
                  @{{var_name}} : {{type}}?
                {% else %}
                  @{{name}}
                {% end %}
              {% else %}
                {% var_name = name.id %}
                {% type = nil %}
              {% end %}
              def {{var_name}}{% if type %} : {{type}}{% end %}
                @{{var_name}}
              end
            {% end %}
          end
        end
        class Reference < Object; end
        struct Value < Object; end
        struct Struct < Value; end

        macro record(__name name, *properties, **kwargs)
          struct {{name.id}}
            {% for property in properties %}
              {% if property.is_a?(Assign) %}
                getter {{property.target.id}}
              {% elsif property.is_a?(TypeDeclaration) %}
                getter {{property.var.id}} : {{property.type}}{% if !property.value.nil? || property.value.stringify == "nil" %} = {{property.value}}{% end %}
              {% else %}
                getter :{{property.id}}
              {% end %}
            {% end %}

            def initialize({{properties.map { |field| "@\#{field.id}".id }.splat}})
            end

            {{yield}}

            def copy_with({{
              properties.map do |property|
                if property.is_a?(Assign)
                  "\#{property.target.id} _\#{property.target.id} = @\#{property.target.id}".id
                elsif property.is_a?(TypeDeclaration)
                  "\#{property.var.id} _\#{property.var.id} = @\#{property.var.id}".id
                else
                  "\#{property.id} _\#{property.id} = @\#{property.id}".id
                end
              end.splat
            }})
              self.class.new({{
                properties.map do |property|
                  if property.is_a?(Assign)
                    "_\#{property.target.id}".id
                  elsif property.is_a?(TypeDeclaration)
                    "_\#{property.var.id}".id
                  else
                    "_\#{property.id}".id
                  end
                end.splat
              }})
            end

            def clone
              self.class.new({{
                properties.map do |property|
                  if property.is_a?(Assign)
                    "@\#{property.target.id}.clone".id
                  elsif property.is_a?(TypeDeclaration)
                    "@\#{property.var.id}.clone".id
                  else
                    "@\#{property.id}.clone".id
                  end
                end.splat
              }})
            end
          end
        end
        CR

      main_src = <<-CR
        require "/stdlib/macros"

        record PlainPoint, x : Int32, y : Int32

        record BlockPoint, a : Int32 do
          def extra : Int32
            a + 1
          end
        end
        CR

      map, builder, ids, _ = build_in_memory(
        {"/stdlib/macros.cr" => stdlib_record, "/proj/main.cr" => main_src},
        ["/proj/main.cr"],
        stdlib_paths: Set{"/stdlib/macros.cr"},
      )

      # Only 1 expansion per record (inner `getter` lines stay on the built-in fast path).
      builder.expansion_count.should eq 2

      plain = map.lookup_path("PlainPoint").not_nil!
      map[plain].sites.size.should eq 1
      map.lookup_member(plain, "initialize").size.should eq 1
      map.lookup_member(plain, "x").size.should eq 1
      map.lookup_member(plain, "y").size.should eq 1
      map.lookup_member(plain, "copy_with").size.should eq 1
      map.lookup_member(plain, "clone").size.should eq 1
      x_site = map.lookup_member(plain, "x").first
      main_src.byte_slice(x_site.item.name_range.start, x_site.item.name_range.size).should eq "x"

      blk = map.lookup_path("BlockPoint").not_nil!
      map[blk].sites.size.should eq 1
      map.lookup_member(blk, "initialize").size.should eq 1
      map.lookup_member(blk, "a").size.should eq 1
      map.lookup_member(blk, "copy_with").size.should eq 1
      map.lookup_member(blk, "clone").size.should eq 1
      extra_site = map.lookup_member(blk, "extra").first
      extra_site.item.exact_source?.should be_true
      inside_offset = main_src.byte_index("a + 1").not_nil!.to_u32
      map.namespace_at(ids["/proj/main.cr"], inside_offset).should eq blk
    end

    it "expands stdlib block-form accessors and suppresses built-in duplicates" do
      stdlib_props = <<-CR
        class Object
          macro getter(*names, &block)
            {% for name in names %}
              {% if name.is_a?(TypeDeclaration) %}
                {% var_name = name.var.id %}
                {% type = name.type %}
                {% if block %}
                  @{{var_name}} : {{type}}?
                {% else %}
                  @{{name}}
                {% end %}
              {% else %}
                {% var_name = name.id %}
                {% type = nil %}
              {% end %}
              def {{var_name}}{% if type %} : {{type}}{% end %}
                {% if block %}
                  if (%value = @{{var_name}}).nil?
                    @{{var_name}} = {{yield}}
                  else
                    %value
                  end
                {% else %}
                  @{{var_name}}
                {% end %}
              end
            {% end %}
          end

          macro property(*names, &block)
            {% for name in names %}
              {% if name.is_a?(TypeDeclaration) %}
                {% var_name = name.var.id %}
                {% type = name.type %}
                {% if block %}
                  @{{var_name}} : {{type}}?
                {% else %}
                  @{{name}}
                {% end %}
              {% else %}
                {% var_name = name.id %}
                {% type = nil %}
              {% end %}
              def {{var_name}}{% if type %} : {{type}}{% end %}
                {% if block %}
                  if (%value = @{{var_name}}).nil?
                    @{{var_name}} = {{yield}}
                  else
                    %value
                  end
                {% else %}
                  @{{var_name}}
                {% end %}
              end
              def {{var_name}}=(@{{var_name}}{% if type %} : {{type}}{% end %})
              end
            {% end %}
          end

          macro class_getter(*names, &block)
            {% for name in names %}
              {% if name.is_a?(TypeDeclaration) %}
                {% var_name = name.var.id %}
                {% type = name.type %}
                {% if block %}
                  @@{{var_name}} : {{type}}?
                {% else %}
                  @@{{name}}
                {% end %}
              {% else %}
                {% var_name = name.id %}
                {% type = nil %}
              {% end %}
              def self.{{var_name}}{% if type %} : {{type}}{% end %}
                {% if block %}
                  if (%value = @@{{var_name}}).nil?
                    @@{{var_name}} = {{yield}}
                  else
                    %value
                  end
                {% else %}
                  @@{{var_name}}
                {% end %}
              end
            {% end %}
          end
        end
        class Reference < Object; end
        CR

      main_src = <<-CR
        require "/stdlib/props"
        class Lazy
          getter x : Int32 { 1 }
          property y : String do
            "hi"
          end
          class_getter count : Int32 { 0 }
          getter plain : Int32
        end
        CR

      map, builder, ids, _ = build_in_memory(
        {"/stdlib/props.cr" => stdlib_props, "/proj/main.cr" => main_src},
        ["/proj/main.cr"],
        stdlib_paths: Set{"/stdlib/props.cr"},
      )

      # Only the 3 block-form accessors expand; `getter plain : Int32` stays built-in.
      builder.expansion_count.should eq 3
      lazy = map.lookup_path("Lazy").not_nil!

      x_ivars = map.lookup_member(lazy, "@x").reject(&.item.origin.assigned_or_param?)
      x_ivars.size.should eq 1
      x_ivars.first.item.detail.should eq "Int32?"
      x_defs = map.lookup_member(lazy, "x")
      x_defs.size.should eq 1
      x_defs.first.item.expansion.should_not be_nil

      y_ivars = map.lookup_member(lazy, "@y").reject(&.item.origin.assigned_or_param?)
      y_ivars.size.should eq 1
      y_ivars.first.item.detail.should eq "String?"
      map.lookup_member(lazy, "y").size.should eq 1
      map.lookup_member(lazy, "y=").size.should eq 1

      c_cvars = map.lookup_member(lazy, "@@count").reject(&.item.origin.assigned_or_param?)
      c_cvars.size.should eq 1
      c_cvars.first.item.detail.should eq "Int32?"
      map.lookup_member(lazy, "self.count").size.should eq 1

      plain_def = map.lookup_member(lazy, "plain").first
      plain_def.item.expansion.should be_nil
      map.expansions.for_file(ids["/proj/main.cr"]).size.should eq 3
    end

    it "expands stdlib bang accessors with nilable ivar/cvar and no duplicates" do
      stdlib_bang = <<-CR
        class Object
          macro getter!(*names)
            {% for name in names %}
              {% if name.is_a?(TypeDeclaration) %}
                {% var_name = name.var.id %}
                {% type = name.type %}
                @{{name}}?
              {% else %}
                {% var_name = name.id %}
                {% type = nil %}
              {% end %}
              def {{var_name}}?{% if type %} : {{type}}?{% end %}
                @{{var_name}}
              end
              def {{var_name}}{% if type %} : {{type}}{% end %}
                @{{var_name}}.not_nil!
              end
            {% end %}
          end

          macro property!(*names)
            {% for name in names %}
              {% if name.is_a?(TypeDeclaration) %}
                {% var_name = name.var.id %}
                {% type = name.type %}
                @{{name}}?
              {% else %}
                {% var_name = name.id %}
                {% type = nil %}
              {% end %}
              def {{var_name}}?{% if type %} : {{type}}?{% end %}
                @{{var_name}}
              end
              def {{var_name}}{% if type %} : {{type}}{% end %}
                @{{var_name}}.not_nil!
              end
              def {{var_name}}=(@{{var_name}}{% if type %} : {{type}}{% end %})
              end
            {% end %}
          end

          macro class_getter!(*names)
            {% for name in names %}
              {% if name.is_a?(TypeDeclaration) %}
                {% var_name = name.var.id %}
                {% type = name.type %}
                @@{{name}}?
              {% else %}
                {% var_name = name.id %}
                {% type = nil %}
              {% end %}
              def self.{{var_name}}?{% if type %} : {{type}}?{% end %}
                @@{{var_name}}
              end
              def self.{{var_name}}{% if type %} : {{type}}{% end %}
                @@{{var_name}}.not_nil!
              end
            {% end %}
          end

          macro class_property!(*names)
            {% for name in names %}
              {% if name.is_a?(TypeDeclaration) %}
                {% var_name = name.var.id %}
                {% type = name.type %}
                @@{{name}}?
              {% else %}
                {% var_name = name.id %}
                {% type = nil %}
              {% end %}
              def self.{{var_name}}?{% if type %} : {{type}}?{% end %}
                @@{{var_name}}
              end
              def self.{{var_name}}{% if type %} : {{type}}{% end %}
                @@{{var_name}}.not_nil!
              end
              def self.{{var_name}}=(@@{{var_name}}{% if type %} : {{type}}{% end %})
              end
            {% end %}
          end
        end
        class Reference < Object; end
        CR

      main_src = <<-CR
        require "/stdlib/bang"
        class Holder
          getter! x : Int32
          property! y : String
          class_getter! cfg : Int32
          class_property! flag : Bool
        end
        CR

      map, builder, _, _ = build_in_memory(
        {"/stdlib/bang.cr" => stdlib_bang, "/proj/main.cr" => main_src},
        ["/proj/main.cr"],
        stdlib_paths: Set{"/stdlib/bang.cr"},
      )

      builder.expansion_count.should eq 4
      holder = map.lookup_path("Holder").not_nil!

      x_ivars = map.lookup_member(holder, "@x").reject(&.item.origin.assigned_or_param?)
      x_ivars.size.should eq 1
      x_ivars.first.item.detail.should eq "Int32?"
      map.lookup_member(holder, "x").size.should eq 1
      map.lookup_member(holder, "x?").size.should eq 1
      map.lookup_member(holder, "x").first.item.expansion.should_not be_nil

      y_ivars = map.lookup_member(holder, "@y").reject(&.item.origin.assigned_or_param?)
      y_ivars.size.should eq 1
      y_ivars.first.item.detail.should eq "String?"
      map.lookup_member(holder, "y").size.should eq 1
      map.lookup_member(holder, "y?").size.should eq 1
      map.lookup_member(holder, "y=").size.should eq 1

      cfg_cvars = map.lookup_member(holder, "@@cfg").reject(&.item.origin.assigned_or_param?)
      cfg_cvars.size.should eq 1
      cfg_cvars.first.item.detail.should eq "Int32?"
      map.lookup_member(holder, "self.cfg").size.should eq 1
      map.lookup_member(holder, "self.cfg?").size.should eq 1

      flag_cvars = map.lookup_member(holder, "@@flag").reject(&.item.origin.assigned_or_param?)
      flag_cvars.size.should eq 1
      flag_cvars.first.item.detail.should eq "Bool?"
      map.lookup_member(holder, "self.flag").size.should eq 1
      map.lookup_member(holder, "self.flag?").size.should eq 1
      map.lookup_member(holder, "self.flag=").size.should eq 1
    end

    it "fails closed to built-in fallback when record, bang, or block accessors have no macro, empty stubs, or raising macros" do
      usage = <<-CR
        record FallbackRec, x : Int32
        class Box
          getter! a : Int32
          getter b : String { "hi" }
        end
        CR

      # 1. No macro definitions at all.
      map1, builder1, _, _ = build_in_memory({"/proj/main.cr" => usage}, ["/proj/main.cr"])
      builder1.expansion_count.should eq 0
      rec1 = map1.lookup_path("FallbackRec").not_nil!
      map1.lookup_member(rec1, "x").size.should eq 1
      map1.lookup_member(rec1, "initialize").size.should eq 1
      box1 = map1.lookup_path("Box").not_nil!
      map1.lookup_member(box1, "a").size.should eq 1
      map1.lookup_member(box1, "a?").size.should eq 1
      map1.lookup_member(box1, "@a").first.item.detail.should eq "Int32?"
      map1.lookup_member(box1, "b").size.should eq 1

      # 2. Empty stdlib prelude stubs must NOT suppress built-in fallback.
      empty_stdlib = <<-CR
        class Object
          macro getter(*names, &block)
          end
          macro getter!(*names)
          end
        end
        class Reference < Object; end
        macro record(name, *props)
        end
        CR
      map2, builder2, _, _ = build_in_memory(
        {"/stdlib/stubs.cr" => empty_stdlib, "/proj/main.cr" => "require \"/stdlib/stubs\"\n#{usage}"},
        ["/proj/main.cr"],
        stdlib_paths: Set{"/stdlib/stubs.cr"},
      )
      builder2.expansion_count.should eq 0
      rec2 = map2.lookup_path("FallbackRec").not_nil!
      map2.lookup_member(rec2, "x").size.should eq 1
      box2 = map2.lookup_path("Box").not_nil!
      map2.lookup_member(box2, "a").size.should eq 1
      map2.lookup_member(box2, "a?").size.should eq 1
      map2.lookup_member(box2, "@a").first.item.detail.should eq "Int32?"
      map2.lookup_member(box2, "b").size.should eq 1

      # 3. Failing/raising macros must fail closed and keep built-in fallback items.
      failing_stdlib = <<-CR
        class Object
          macro getter(*names, &block)
            {% raise "boom getter" %}
          end
          macro getter!(*names)
            {% raise "boom getter!" %}
          end
        end
        class Reference < Object; end
        macro record(name, *props)
          {% raise "boom record" %}
        end
        CR
      map3, _, _, _ = build_in_memory(
        {"/stdlib/fail.cr" => failing_stdlib, "/proj/main.cr" => "require \"/stdlib/fail\"\n#{usage}"},
        ["/proj/main.cr"],
        stdlib_paths: Set{"/stdlib/fail.cr"},
      )
      rec3 = map3.lookup_path("FallbackRec").not_nil!
      map3.lookup_member(rec3, "x").size.should eq 1
      box3 = map3.lookup_path("Box").not_nil!
      map3.lookup_member(box3, "a").size.should eq 1
      map3.lookup_member(box3, "a?").size.should eq 1
      map3.lookup_member(box3, "@a").first.item.detail.should eq "Int32?"
      map3.lookup_member(box3, "b").size.should eq 1
    end

    it "keeps the built-in fast path for all plain no-block accessors and forward_missing_to even with stdlib macros" do
      stdlib = <<-CR
        class Object
          macro getter(*names, &block); def bad_g; end; end
          macro setter(*names); def bad_s; end; end
          macro property(*names, &block); def bad_p; end; end
          macro getter?(*names, &block); def bad_gq; end; end
          macro property?(*names, &block); def bad_pq; end; end
          macro class_getter(*names, &block); def bad_cg; end; end
          macro class_setter(*names); def bad_cs; end; end
          macro class_property(*names, &block); def bad_cp; end; end
          macro class_getter?(*names, &block); def bad_cgq; end; end
          macro class_property?(*names, &block); def bad_cpq; end; end
          macro forward_missing_to(target); def bad_fmt; end; end
        end
        class Reference < Object; end
        CR

      main_src = <<-CR
        require "/stdlib/all"
        class Fast
          getter a : Int32
          setter b : Int32
          property c : Int32
          getter? d : Bool
          property? e : Bool
          class_getter f : Int32
          class_setter g : Int32
          class_property h : Int32
          class_getter? i : Bool
          class_property? j : Bool
          forward_missing_to @inner
        end
        CR

      map, builder, _, _ = build_in_memory(
        {"/stdlib/all.cr" => stdlib, "/proj/main.cr" => main_src},
        ["/proj/main.cr"],
        stdlib_paths: Set{"/stdlib/all.cr"},
      )
      builder.expansion_count.should eq 0
      fast = map.lookup_path("Fast").not_nil!
      map.lookup_member(fast, "a").size.should eq 1
      map.lookup_member(fast, "c=").size.should eq 1
      map.lookup_member(fast, "d?").size.should eq 1
      map.lookup_member(fast, "self.f").size.should eq 1
      map.lookup_member(fast, "method_missing").first.item.detail.should eq "@inner"
      map.lookup_member(fast, "bad_fmt").should be_empty
    end
  end

  describe "ASTNode#doc" do
    it "reads leading doc comments on Def and TypeDeclaration nodes without leaking inline or detached comments" do
      src = <<-CR
        annotation Mark
        end

        class DocHost
          macro method_added(method)
            {% if method.doc != "" %}
              # {{method.doc.gsub(/\\n/, "\\n# ").id}}
              def copy_{{method.name}}; end
            {% else %}
              def nodoc_{{method.name}}; end
            {% end %}
          end

          # First line.
          # Second line.
          @[Mark]
          private def documented; end

          # Detached comment.

          def detached; end
        end

        macro doc_fields(*fields)
          {% for f in fields %}
            {% if f.is_a?(TypeDeclaration) %}
              {% if f.doc != "" %}
                # {{f.doc.gsub(/\\n/, "\\n# ").id}}
                def {{f.var.id}} : {{f.type}}; end
              {% else %}
                def nodoc_{{f.var.id}} : {{f.type}}; end
              {% end %}
            {% end %}
          {% end %}
        end

        class FieldDocs
          doc_fields(
            # X coord.
            # Must be >= 0.
            x : Int32,
            y : String,
          )

          # Outer call doc must not leak to inline arguments.
          doc_fields a : Int32, b : Int32
        end
        CR

      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      host = map.lookup_path("DocHost").not_nil!
      copy_doc = map.lookup_member(host, "copy_documented").first.item
      copy_doc.doc.should eq "First line.\nSecond line."
      map.lookup_member(host, "nodoc_detached").size.should eq 1
      map.lookup_member(host, "copy_detached").should be_empty

      fdocs = map.lookup_path("FieldDocs").not_nil!
      x_def = map.lookup_member(fdocs, "x").first.item
      x_def.doc.should eq "X coord.\nMust be >= 0."
      map.lookup_member(fdocs, "nodoc_y").size.should eq 1
      map.lookup_member(fdocs, "nodoc_a").size.should eq 1
      map.lookup_member(fdocs, "nodoc_b").size.should eq 1
      map.lookup_member(fdocs, "a").should be_empty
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
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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

      map1, _, _, _ = build_in_memory(base_files, ["/proj/main.cr"], cache: cache)
      cache.misses.should eq 1
      cache.hits.should eq 0
      map1.lookup_member(map1.lookup_path("Box").not_nil!, "get_alpha").size.should eq 1

      # Second identical build hits the cache without running the expander.
      map2, _, _, _ = build_in_memory(base_files, ["/proj/main.cr"], cache: cache)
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
      m1, _, _, _ = build_in_memory(files_v1, ["/proj/main.cr"], cache: split_cache)
      split_cache.misses.should eq 1
      split_cache.hits.should eq 0
      m1.lookup_member(m1.lookup_path("Box").not_nil!, "get_alpha").size.should eq 1
      m1.lookup_member(m1.lookup_path("Box").not_nil!, "get_beta").should be_empty

      # Same files -> hit!
      build_in_memory(files_v1, ["/proj/main.cr"], cache: split_cache)
      split_cache.hits.should eq 1

      # Add BETA to consts.cr -> main.cr key is identical, but TypeMetaRead fails!
      files_v2 = files_v1.merge({"/proj/consts.cr" => "class Box\n  ALPHA = 1\n  BETA = 2\nend\n"})
      m3, _, _, _ = build_in_memory(files_v2, ["/proj/main.cr"], cache: split_cache)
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
      ExpansionCache::MAX_ENTRIES.should eq 65_536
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
      m1, _, _, _ = build_in_memory(files, ["/proj/main.cr"], cache: cache)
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

      m3, _, _, _ = build_in_memory({"/proj/main.cr" => src_u}, ["/proj/main.cr"], cache: cache)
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
      m1, _, _, _ = build_in_memory(files, [main], cache: cache)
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

      m2, _, _, _ = build_in_memory(files, [main], cache: cache)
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
      m3, _, _, _ = build_in_memory(shifted, [main], cache: cache)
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
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
      map, _, ids, _ = build_in_memory({path => src}, [path])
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
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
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

  describe "early cutoff for reflecting DSL macros" do
    reflect_src = <<-CR
      class Foo; end
      class Bar; end

      macro defined_if(t, &block)
        {% if t.resolve? %}
          class {{@type.name == "main" ? "Gen".id : "Other".id}}
            {{yield}}
          end
        {% end %}
      end

      defined_if(::Foo) do
        def work
          1
        end
      end
      CR

    it "edits a def body inside a reflecting macro block in place" do
      with_temp_project({
        "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
        "src/app.cr" => reflect_src,
      }) do |root|
        vfs = VFS.new
        proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
        idx = Workspace::Index.new(proj, vfs)
        idx.load(workers: 1)
        map = idx.def_map
        uri = VFS.uri_for(File.join(root, "src/app.cr"))
        state = vfs.open(uri, reflect_src, 1)
        idx.update(state).should be_false

        exp = map.expansions.for_file(state.id).find! { |e| e.macro_name == "defined_if" }
        exp.pure?.should be_false
        exp.reads.any?(PathRead).should be_true
        exp.reads.any?(TypeMetaRead).should be_true

        edited = reflect_src.sub("    1\n", "    100 + 200\n")
        edited.should_not eq reflect_src
        idx.update(vfs.open(uri, edited, 2)).should be_false
        idx.rebuilds.should eq 1
        idx.def_map.should be map

        gen = map.lookup_path("Gen").not_nil!
        work = map.lookup_member(gen, "work").first
        work.item.exact_source?.should be_true
        edited.byte_slice(work.item.range.start, work.item.range.size).should contain("100 + 200")
        offset = edited.byte_index("100 + 200").not_nil!.to_u32
        map.namespace_at(state.id, offset).should eq gen
      end
    end

    it "rebuilds when the edit makes the macro ask a new question" do
      with_temp_project({
        "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
        "src/app.cr" => reflect_src,
      }) do |root|
        vfs = VFS.new
        proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
        idx = Workspace::Index.new(proj, vfs)
        idx.load(workers: 1)
        idx.def_map
        uri = VFS.uri_for(File.join(root, "src/app.cr"))
        idx.update(vfs.open(uri, reflect_src, 1)).should be_false

        # `::Bar` also resolves, so the declarations are the same; only the
        # path the macro asks about is new.
        bar_src = reflect_src.sub("defined_if(::Foo)", "defined_if(::Bar)")
        bar_src.should_not eq reflect_src
        idx.update(vfs.open(uri, bar_src, 2)).should be_true
        map2 = idx.def_map
        idx.rebuilds.should eq 2
        map2.lookup_member(map2.lookup_path("Gen").not_nil!, "work").size.should eq 1
      end
    end

    it "rebuilds when a read answer differs only because a later declaration exists" do
      src = <<-CR
        macro either(&block)
          {% if ::Later.resolve? %}
            class Gen
              {{yield}}
            end
          {% else %}
            class Gen
              {{yield}}
            end
          {% end %}
        end

        either do
          def work
            1
          end
        end

        class Later; end
        CR
      with_temp_project({
        "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
        "src/app.cr" => src,
      }) do |root|
        vfs = VFS.new
        proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
        idx = Workspace::Index.new(proj, vfs)
        idx.load(workers: 1)
        idx.def_map
        uri = VFS.uri_for(File.join(root, "src/app.cr"))
        idx.update(vfs.open(uri, src, 1)).should be_false

        # At the call, `::Later` does not exist yet; in the finished map it
        # does. Same declarations either way, but the answer changed.
        edited = src.sub("    1\n", "    2\n")
        edited.should_not eq src
        idx.update(vfs.open(uri, edited, 2)).should be_true
        idx.def_map
        idx.rebuilds.should eq 2
      end
    end
  end

  describe "build stats" do
    it "counts expansions, expansion bytes, and failures" do
      src = <<-CR
        macro make(name)
          class {{name}}; end
        end

        macro broken
          {% raise "no" %}
        end

        make A
        make B
        broken
        CR
      map, builder, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      stats = map.stats
      stats.expansions.should eq 2
      stats.failed.should eq 1
      stats.capped?.should be_false
      stats.hooks_capped?.should be_false
      stats.expansion_bytes.should be > 0
      stats.expansion_bytes.should eq map.expansions.expansions.sum(&.text.bytesize)
      builder.stats.should eq stats
    end

    it "reports the expansion cap and stops expanding later calls" do
      src = <<-CR
        macro make(name)
          class {{name}}; end
        end
        make A
        make B
        CR
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], max_expansions: 1)
      map.stats.capped?.should be_true
      map.stats.expansions.should eq 1
      map.lookup_path("A").should_not be_nil
      map.lookup_path("B").should be_nil
    end

    it "reports the finished-hook cap" do
      src = <<-CR
        class A
          macro finished
            def a_done; end
          end
        end

        class B
          macro finished
            def b_done; end
          end
        end
        CR
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], max_finished_hooks: 1)
      map.stats.hooks_capped?.should be_true
      a = map.lookup_path("A").not_nil!
      b = map.lookup_path("B").not_nil!
      map.lookup_member(a, "a_done").size.should eq 1
      map.lookup_member(b, "b_done").should be_empty
    end

    it "does not starve finished hooks when the main walk hits max_expansions" do
      src = <<-CR
        macro make(name)
          class {{name}}; end
        end

        class HookHost
          macro finished
            def finished_ok; end
          end
        end

        make A
        make B
        CR
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], max_expansions: 1)
      map.stats.capped?.should be_true
      map.stats.hooks_capped?.should be_false
      map.lookup_path("A").should_not be_nil
      map.lookup_path("B").should be_nil
      host = map.lookup_path("HookHost").not_nil!
      map.lookup_member(host, "finished_ok").size.should eq 1
    end

    it "caps finished-hook expansions with max_finished_expansions independently of the main walk" do
      src = <<-CR
        macro make(name)
          class {{name}}; end
        end

        class HookHost
          macro finished
            make Done1
            make Done2
          end
        end
        CR
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], max_finished_expansions: 2)
      map.stats.hooks_capped?.should be_true
      map.stats.capped?.should be_false
      map.lookup_path("HookHost::Done1").should_not be_nil
      map.lookup_path("HookHost::Done2").should be_nil
    end

    it "does not charge failed attempts or empty inline/hook outputs against max_expansions on cold or warm builds" do
      cache = ExpansionCache.new
      src = <<-CR
        macro make(name)
          class {{name}}; end
        end

        macro broken
          {% raise "no" %}
        end

        class Base
          macro inherited
          end
        end

        class Kid < Base
          {% if @type.name == "Nope" %}
            def never; end
          {% end %}
        end

        broken
        make A
        make B
        CR
      2.times do
        map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], cache: cache, max_expansions: 1)
        map.stats.expansions.should eq 1
        map.stats.failed.should eq 1
        map.stats.capped?.should be_true
        map.lookup_path("A").should_not be_nil
        map.lookup_path("B").should be_nil
      end
    end

    it "isolates runaway nested fan-out per root without capping later roots or required files" do
      files = {
        "/proj/other.cr" => <<-CR,
          macro other_chain(n)
            {% if n > 0 %}
              def other_step_{{n}}; end
              other_chain({{n - 1}})
            {% end %}
          end
          other_chain(2)
          CR
        "/proj/main.cr" => <<-CR,
          macro req_and_nest
            require "./other"
            chain(3)
          end

          macro chain(n)
            {% if n > 0 %}
              def chain_step_{{n}}; end
              chain({{n - 1}})
            {% end %}
          end

          macro bomb(n)
            {% if n > 0 %}
              def step_{{n}}; end
              bomb({{n - 1}})
            {% end %}
          end

          macro make(name)
            class {{name}}; end
          end

          req_and_nest
          bomb(5)
          make After
          CR
      }
      map, _, _, _ = build_in_memory(files, ["/proj/main.cr"], max_nested_per_root: 2)
      map.stats.root_capped?.should be_true
      map.stats.capped?.should be_false
      prog(map, "other_step_2").size.should eq 1
      prog(map, "other_step_1").size.should eq 1
      prog(map, "chain_step_3").size.should eq 1
      prog(map, "chain_step_2").size.should eq 1
      prog(map, "chain_step_1").should be_empty
      prog(map, "step_5").size.should eq 1
      prog(map, "step_4").size.should eq 1
      prog(map, "step_3").size.should eq 1
      prog(map, "step_2").should be_empty
      map.lookup_path("After").should_not be_nil
    end

    it "caps total expansion bytes with max_expansion_bytes" do
      src = <<-CR
        macro make(name)
          class {{name}}
            def very_long_generated_method_name_to_exceed_fifty_bytes; end
          end
        end
        make First
        make Second
        CR
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], max_expansion_bytes: 50_i64)
      map.stats.bytes_capped?.should be_true
      map.stats.capped?.should be_true
      map.lookup_path("First").should_not be_nil
      map.lookup_path("Second").should be_nil
    end

    it "caps build wall-clock time with max_expansion_time" do
      src = <<-CR
        macro make(name)
          class {{name}}; end
        end
        make First
        make Second
        CR
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], max_expansion_time: 1.nanosecond)
      map.stats.timed_out?.should be_true
      map.stats.capped?.should be_true
      map.lookup_path("Second").should be_nil
    end

    it "treats max_expansions: 0 as unlimited" do
      src = <<-CR
        macro make(name)
          class {{name}}; end
        end
        make A
        make B
        make C
        make D
        make E
        CR
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], max_expansions: 0)
      map.stats.expansions.should eq 5
      map.stats.capped?.should be_false
      %w(A B C D E).each { |name| map.lookup_path(name).should_not be_nil }
    end
  end
end

describe "DefMapBuilder inline macros" do
  it "expands {% for %} at the top level and inside a class" do
    src = <<-CR
      {% for name in ["a", "b"] %}
        def top_{{name.id}}; end
        class Top{{name.id.upcase.id}}
        end
        CONST_{{name.id.upcase.id}} = 1
      {% end %}

      class Host
        {% for name in ["c"] %}
          def inner_{{name.id}}; end
          INNER_{{name.id.upcase.id}} = 2
        {% end %}
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])

    prog(map, "top_a").size.should eq 1
    prog(map, "top_b").size.should eq 1
    prog(map, "CONST_A").size.should eq 1
    prog(map, "CONST_B").size.should eq 1
    map.lookup_path("TopA").should_not be_nil
    map.lookup_path("TopB").should_not be_nil
    mem(map, "Host", "inner_c").size.should eq 1
    mem(map, "Host", "INNER_C").size.should eq 1
    mem(map, "Host", "INNER_C").first.item.detail.should eq "2"
  end

  it "keeps macro vars inside one {% begin %} and does not leak them across standalone nodes" do
    src = <<-CR
      {% begin %}
        {% x = "alpha" %}
        {{ x.id }}
        {% for i in [1, 2] %}
          def {{x.id}}_{{i}}; end
        {% end %}
      {% end %}
      {% y = "nope" %}
      {{ y.id }}
      class AfterLeak
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    begin_exp = map.expansions.expansions.find { |e| e.macro_name == "{% begin %}" }.not_nil!
    begin_exp.text.should contain("alpha")
    map.expansions.expansions.none? { |e| e.text.strip == "nope" }.should be_true
    prog(map, "alpha_1").size.should eq 1
    prog(map, "alpha_2").size.should eq 1
    prog(map, "nope").should be_empty
    map.lookup_path("AfterLeak").should_not be_nil
  end

  it "expands a standalone {{ }} inside a flag-known {% if %}" do
    src = <<-CR
      {% if flag?(:linux) %}
        {{ "def from_flag; end".id }}
      {% end %}
      class AfterFlag
      end
      CR
    map, _, _, _ = build_in_memory(
      {"/proj/main.cr" => src},
      ["/proj/main.cr"],
      flags: Set{"linux"},
    )
    prog(map, "from_flag").size.should eq 1
    map.lookup_path("AfterFlag").should_not be_nil
  end

  it "takes the reflected branch of {% if %} and drops the static fallback" do
    src = <<-CR
      class C
        {% if @type.class? %}
          def from_class; end
        {% else %}
          def from_other; end
        {% end %}
      end
      module M
        {% if @type.class? %}
          def from_class; end
        {% else %}
          def from_other; end
        {% end %}
      end
      {% if compare_versions(Crystal::VERSION, "1.0.0") >= 0 %}
        class OnNew
        end
      {% else %}
        class OnOld
        end
      {% end %}
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])

    mem(map, "C", "from_class").size.should eq 1
    mem(map, "C", "from_other").should be_empty
    mem(map, "M", "from_other").size.should eq 1
    mem(map, "M", "from_class").should be_empty
    map.lookup_path("OnNew").not_nil!
    map[map.lookup_path("OnNew").not_nil!].sites.size.should eq 1
    map.lookup_path("OnOld").should be_nil
  end

  it "keeps both static branches when {% if env %} fails closed" do
    src = <<-CR
      {% if env("FOO") %}
        class EnvThen
        end
      {% else %}
        class EnvElse
        end
      {% end %}
      class EnvAfter
      end
      CR
    cache = ExpansionCache.new
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], cache: cache)
    cache.misses.should eq 1
    cache.hits.should eq 0

    then_id = map.lookup_path("EnvThen").not_nil!
    else_id = map.lookup_path("EnvElse").not_nil!
    map[then_id].sites.size.should eq 1
    map[else_id].sites.size.should eq 1
    map.lookup_path("EnvAfter").should_not be_nil

    map2, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], cache: cache)
    cache.hits.should eq 1
    cache.misses.should eq 1
    map2[map2.lookup_path("EnvThen").not_nil!].sites.size.should eq 1
    map2[map2.lookup_path("EnvElse").not_nil!].sites.size.should eq 1
  end

  it "expands {% begin %} with an assignment, a spliced def, and {% for %}" do
    src = <<-CR
      {% begin %}
        {% x = "beta" %}
        def {{x.id}}; end
        {% for i in [1, 2] %}
          def beta_extra_{{i}}; end
        {% end %}
      {% end %}
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    prog(map, "beta").size.should eq 1
    prog(map, "beta_extra_1").size.should eq 1
    prog(map, "beta_extra_2").size.should eq 1
    map[DefMap::PROGRAM].members.each_key do |name|
      name.should_not contain("{{")
      name.should_not contain("%")
    end
  end

  it "skips the rest of a file, including from a required file, without skipping the requirer" do
    files = {
      "/proj/a.cr" => <<-CR,
        class KeptByReq
        end
        {% skip_file if compare_versions(Crystal::VERSION, "0.1.0") > 0 %}
        class SkippedByReq
        end
        CR
      "/proj/main.cr" => <<-CR,
        require "./a"
        class InMain
        end
        {% if compare_versions(Crystal::VERSION, "9.0.0") > 0 %}
          {% skip_file %}
        {% end %}
        class StillHere
        end
        {% if compare_versions(Crystal::VERSION, "1.0.0") > 0 %}
          {% skip_file %}
        {% end %}
        class NotHere
        end
        CR
    }
    map, _, _, _ = build_in_memory(files, ["/proj/main.cr"])
    map.lookup_path("KeptByReq").should_not be_nil
    map.lookup_path("SkippedByReq").should be_nil
    map.lookup_path("InMain").should_not be_nil
    map.lookup_path("StillHere").should_not be_nil
    map.lookup_path("NotHere").should be_nil
  end

  it "skips the remainder of a class from a type-body skip_file and keeps the next class" do
    src = <<-CR
      class Box
        def inside; end
        {% skip_file if compare_versions(Crystal::VERSION, "1.0.0") > 0 %}
        def skipped_inside; end
      end
      class AfterBox
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    mem(map, "Box", "inside").size.should eq 1
    mem(map, "Box", "skipped_inside").should be_empty
    map.lookup_path("AfterBox").should_not be_nil
  end

  it "propagates skip_file from a macro call to the enclosing class and stops there" do
    src = <<-CR
      class Box
        macro m
          def from_macro; end
          {% skip_file %}
          def skipped_macro; end
        end
        def before; end
        m
        def after_call; end
      end
      class AfterBox
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    mem(map, "Box", "before").size.should eq 1
    mem(map, "Box", "from_macro").size.should eq 1
    mem(map, "Box", "skipped_macro").should be_empty
    mem(map, "Box", "after_call").should be_empty
    map.lookup_path("AfterBox").should_not be_nil
  end
end

describe "standalone macro expressions in broken flag branches" do
  it "expands the valid statement only when its flag is set" do
    src = <<-CR
      {% if flag?(:demo) %}
        {{ "def ok; end".id }}
        def broken(
      {% end %}
      CR
    path = "/proj/main.cr"
    enabled, _, _, _ = build_in_memory({path => src}, [path], flags: Set{"demo"})
    disabled, _, _, _ = build_in_memory({path => src}, [path])
    prog(enabled, "ok").size.should eq 1
    prog(disabled, "ok").should be_empty
  end
end

describe "DefMapBuilder macro hooks" do
  it "runs inherited on struct creation before its body and does not rerun on reopen" do
    src = <<-CR
      abstract struct Base
        macro inherited
          def from_base; end
        end
      end

      struct Child < Base
        {% if @type.has_method?(:from_base) %}
          def saw_hook; end
        {% end %}
      end

      struct Child
        def reopened; end
      end
      CR
    path = "/proj/main.cr"
    map, _, _, _ = build_in_memory({path => src}, [path])
    mem(map, "Child", "from_base").size.should eq 1
    mem(map, "Child", "saw_hook").size.should eq 1
    mem(map, "Child", "reopened").size.should eq 1
    mem(map, "Base", "from_base").should be_empty
  end

  it "runs inherited before the subclass body, superclass then ancestor, and not on reopen" do
    src = <<-CR
      class Grand
        macro inherited
          G_{{@type.name.id.upcase.id}} = 1
          def grand_{{@type.name.id.downcase.id}}; end
        end
      end

      class Mid < Grand
        macro inherited
          {% g = "G_" + @type.name.id.upcase.id %}
          {% if @type.constants.includes?(g) %}
            def mid_after_grand; end
          {% else %}
            def mid_before_grand; end
          {% end %}
          def mid_{{@type.name.id.downcase.id}}; end
        end
      end

      class Sub < Mid
        {% if @type.has_constant?(:G_SUB) %}
          def body_saw_grand; end
        {% else %}
          def body_missed_grand; end
        {% end %}
        {% if @type.has_method?(:mid_sub) %}
          def body_saw_mid; end
        {% else %}
          def body_missed_mid; end
        {% end %}
      end

      class Sub
        def reopened; end
      end

      class Base
        macro inherited
          def hook_one; end
        end
        macro inherited
          {% if @type.has_method?(:hook_one) %}
            def hook_two; end
          {% end %}
        end
      end
      class Child < Base
      end
      class Child
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])

    mem(map, "Sub", "mid_sub").size.should eq 1
    mem(map, "Sub", "grand_sub").size.should eq 1
    mem(map, "Sub", "G_SUB").size.should eq 1
    mem(map, "Sub", "mid_before_grand").size.should eq 1
    mem(map, "Sub", "mid_after_grand").should be_empty
    mem(map, "Mid", "mid_sub").should be_empty
    mem(map, "Grand", "grand_sub").should be_empty
    mem(map, "Sub", "body_saw_mid").size.should eq 1
    mem(map, "Sub", "body_missed_mid").should be_empty
    mem(map, "Sub", "body_saw_grand").size.should eq 1
    mem(map, "Sub", "body_missed_grand").should be_empty
    mem(map, "Sub", "reopened").size.should eq 1

    mem(map, "Child", "hook_one").size.should eq 1
    mem(map, "Child", "hook_two").size.should eq 1
    mem(map, "Base", "hook_one").should be_empty
  end

  it "runs included at the include, chains another include, and can emit macro finished" do
    src = <<-CR
      module Inner
        macro included
          FROM_INNER = 1
        end
      end

      module Outer
        macro included
          include Inner
          {% if @type.has_method?(:before_include) %}
            def saw_before; end
          {% end %}
          {% if @type.has_method?(:after_include) %}
            def saw_after; end
          {% else %}
            def missed_after; end
          {% end %}
        end
      end

      module Plug
        macro included
          macro finished
            {% verbatim do %}
              {% if @type.has_constant?(:DIRECT) %}
                AFTER_DIRECT = 1
              {% end %}
              {% for s in @type.subclasses %}
                def child_{{s.name.downcase.id}}; end
              {% end %}
            {% end %}
          end
        end
      end

      class Host
        def before_include; end
        include Outer
        def after_include; end
      end

      class Model
        macro finished
          DIRECT = 1
        end
        include Plug
      end
      class Child < Model
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])

    mem(map, "Host", "FROM_INNER").size.should eq 1
    mem(map, "Host", "saw_before").size.should eq 1
    mem(map, "Host", "missed_after").size.should eq 1
    mem(map, "Host", "saw_after").should be_empty
    mem(map, "Host", "before_include").size.should eq 1
    mem(map, "Host", "after_include").size.should eq 1
    map[map.lookup_path("Host").not_nil!].include_refs.map(&.[0]).should eq ["Outer", "Inner"]
    mem(map, "Inner", "FROM_INNER").should be_empty

    mem(map, "Model", "DIRECT").size.should eq 1
    mem(map, "Model", "AFTER_DIRECT").size.should eq 1
    mem(map, "Model", "child_child").size.should eq 1
  end

  it "runs extended on the target with @type equal to that target" do
    src = <<-CR
      module Extensions
        macro extended
          def self.foo; end
          def on_{{@type.name.downcase.id}}; end
          {% if @type.has_method?(:before_extend) %}
            def saw_before; end
          {% end %}
          {% if @type.has_method?(:after_extend) %}
            def saw_after; end
          {% else %}
            def missed_after; end
          {% end %}
        end
      end
      class Target
        def before_extend; end
        extend Extensions
        def after_extend; end
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    mem(map, "Target", "self.foo").size.should eq 1
    mem(map, "Target", "on_target").size.should eq 1
    mem(map, "Target", "saw_before").size.should eq 1
    mem(map, "Target", "missed_after").size.should eq 1
    mem(map, "Target", "saw_after").should be_empty
    mem(map, "Extensions", "self.foo").should be_empty
  end

  it "passes the Def to method_added and does not re-enter the hook for defs it emits" do
    src = <<-CR
      annotation Mark
      end

      class Host
        def early; end

        macro method_added(method)
          def nargs_{{method.name.id}}_{{method.args.size}}; end
          {% if method.args.size > 0 %}
            def names_{{method.name.id}}_{{method.args.map(&.name).join("_").id}}; end
          {% end %}
          {% if ann = method.annotation(Mark) %}
            def marked_{{method.name.id}}_{{ann[0].id}}; end
          {% end %}
          def helper_{{method.name.id}}; end
        end

        @[Mark(7)]
        def alpha(x : Int32, y : String); end

        def self.beta; end

        def plain; end
      end

      def outside; end
      CR
    map, builder, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])

    mem(map, "Host", "early").size.should eq 1
    mem(map, "Host", "nargs_early_0").should be_empty
    mem(map, "Host", "helper_early").should be_empty
    mem(map, "Host", "nargs_alpha_2").size.should eq 1
    mem(map, "Host", "names_alpha_x_y").size.should eq 1
    mem(map, "Host", "marked_alpha_7").size.should eq 1
    mem(map, "Host", "helper_alpha").size.should eq 1
    mem(map, "Host", "helper_helper_alpha").should be_empty
    mem(map, "Host", "nargs_helper_alpha_0").should be_empty
    mem(map, "Host", "self.beta").size.should eq 1
    mem(map, "Host", "nargs_beta_0").should be_empty
    mem(map, "Host", "helper_beta").should be_empty
    mem(map, "Host", "nargs_plain_0").size.should eq 1
    mem(map, "Host", "names_plain").should be_empty
    mem(map, "Host", "helper_plain").size.should eq 1
    mem(map, "Host", "helper_helper_plain").should be_empty
    prog(map, "outside").size.should eq 1
    prog(map, "helper_outside").should be_empty
    builder.expansion_count.should eq 2
  end

  it "does not let one method_added hook see defs emitted by another" do
    src = <<-CR
      class Host
        macro method_added(method)
          def from_one_{{method.name.id}}; end
        end
        macro method_added(method)
          def from_two_{{method.name.id}}; end
        end
        def alpha; end
      end
      CR
    map, builder, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    mem(map, "Host", "from_one_alpha").size.should eq 1
    mem(map, "Host", "from_two_alpha").size.should eq 1
    mem(map, "Host", "from_two_from_one_alpha").should be_empty
    mem(map, "Host", "from_one_from_two_alpha").should be_empty
    builder.expansion_count.should eq 2
  end

  it "does not fire a macro inherited that appears after the subclass, even when the subclass is reopened" do
    src = <<-CR
      class Parent
      end
      class Child < Parent
      end
      class Parent
        macro inherited
          def from_late; end
        end
      end
      class Child < Parent
        def inside; end
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    mem(map, "Child", "from_late").should be_empty
    mem(map, "Child", "inside").size.should eq 1
    mem(map, "Parent", "from_late").should be_empty
  end

  it "runs finished after every required file, in FIFO order, including hooks emitted by included" do
    files = {
      "/proj/base.cr" => <<-CR,
        class Base
          macro finished
            {% for s in @type.subclasses %}
              def sub_{{s.name.downcase.id}}; end
            {% end %}
            {% for c in @top_level.constants %}
              def top_{{c.downcase.id}}; end
            {% end %}
          end
        end
        CR
      "/proj/main.cr" => <<-CR,
        require "./base"
        TOP_MARK = 1
        class Kid < Base
        end
        LATER_MARK = 2
        CR
    }
    map, _, _, _ = build_in_memory(files, ["/proj/main.cr"])
    mem(map, "Base", "sub_kid").size.should eq 1
    mem(map, "Base", "top_top_mark").size.should eq 1
    mem(map, "Base", "top_later_mark").size.should eq 1
  end

  it "lets finished emit a subclass, another finished hook, and respects the hook cap" do
    src = <<-CR
      class Base
        macro inherited
          def hooked; end
        end
      end
      macro finished
        class Late < Base
        end
        macro finished
          NESTED_FINISHED = 1
        end
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    mem(map, "Late", "hooked").size.should eq 1
    prog(map, "NESTED_FINISHED").size.should eq 1

    cap = <<-CR
      macro burst
        {% for i in 1..11 %}
          macro finished
            F_{{i}} = 1
          end
        {% end %}
      end
      burst
      CR
    capped, builder, _, _ = build_in_memory({"/proj/cap.cr" => cap}, ["/proj/cap.cr"], max_finished_hooks: 10)
    prog(capped, "F_1").size.should eq 1
    prog(capped, "F_10").size.should eq 1
    prog(capped, "F_11").should be_empty
    builder.expansion_count.should eq 11
    capped.stats.hooks_capped?.should be_true
  end
end

describe "DefMapBuilder expansion cache and incrementality" do
  it "caches inline macros and invalidates them when reflected constants change" do
    cache = ExpansionCache.new
    files_v1 = {
      "/proj/consts.cr" => "class Box\n  ALPHA = 1\nend\n",
      "/proj/main.cr"   => <<-CR,
        require "./consts"
        class Box
          {% for c in @type.constants %}
            def saw_{{c.downcase.id}}; end
          {% end %}
        end
        CR
    }
    map1, _, _, _ = build_in_memory(files_v1, ["/proj/main.cr"], cache: cache)
    cache.misses.should eq 1
    cache.hits.should eq 0
    mem(map1, "Box", "saw_alpha").size.should eq 1
    mem(map1, "Box", "saw_beta").should be_empty

    build_in_memory(files_v1, ["/proj/main.cr"], cache: cache)
    cache.hits.should eq 1
    cache.misses.should eq 1

    files_v2 = files_v1.merge({"/proj/consts.cr" => "class Box\n  ALPHA = 1\n  BETA = 2\nend\n"})
    map3, _, _, _ = build_in_memory(files_v2, ["/proj/main.cr"], cache: cache)
    cache.misses.should eq 2
    cache.hits.should eq 1
    mem(map3, "Box", "saw_alpha").size.should eq 1
    mem(map3, "Box", "saw_beta").size.should eq 1
  end

  it "caches inherited hooks and invalidates them when the superclass constants change" do
    cache = ExpansionCache.new
    base = <<-CR
      class Base
        A = 1
        macro inherited
          {% for c in @type.superclass.constants %}
            def saw_{{c.downcase.id}}; end
          {% end %}
        end
      end
      CR
    main = <<-CR
      require "./base"
      class Sub < Base
      end
      CR
    files_v1 = {"/proj/base.cr" => base, "/proj/main.cr" => main}
    map1, _, _, _ = build_in_memory(files_v1, ["/proj/main.cr"], cache: cache)
    cache.misses.should eq 1
    mem(map1, "Sub", "saw_a").size.should eq 1
    mem(map1, "Sub", "saw_b").should be_empty

    build_in_memory(files_v1, ["/proj/main.cr"], cache: cache)
    cache.hits.should eq 1
    cache.misses.should eq 1

    base2 = base.sub("A = 1\n", "A = 1\n  B = 2\n")
    files_v2 = {"/proj/base.cr" => base2, "/proj/main.cr" => main}
    map3, _, _, _ = build_in_memory(files_v2, ["/proj/main.cr"], cache: cache)
    cache.misses.should eq 2
    cache.hits.should eq 1
    mem(map3, "Sub", "saw_a").size.should eq 1
    mem(map3, "Sub", "saw_b").size.should eq 1
  end

  it "refuses an in-place update when an inline macro changes and still updates a plain macro call" do
    path = "/proj/main.cr"
    both_old = <<-CR
      macro gen(x)
        def from_call
          {{x}}
        end
      end
      gen 1
      {% for i in [1, 2] %}
        def m_{{i}}; end
      {% end %}
      CR
    both_new = both_old.sub("gen 1", "gen 2").sub("[1, 2]", "[1, 2, 3]")
    map, builder, ids, trees = build_in_memory({path => both_old}, [path])
    fid = ids[path]
    old_tree = trees[fid]
    parser = Syntax::Parser.new
    new_tree = Items::Lower.lower(parser.parse(both_new))
    old_tree.structural_fingerprint.should eq new_tree.structural_fingerprint
    old_tree.fingerprint.should_not eq new_tree.fingerprint
    builder.try_update_in_place(map, fid, old_tree, new_tree, both_new).should be_false
    prog(map, "m_1").size.should eq 1
    prog(map, "m_2").size.should eq 1
    prog(map, "m_3").should be_empty
    map.expansions.for_file(fid).find { |e| e.macro_name == "gen" }.not_nil!.text.should contain("1")

    call_old = <<-CR
      macro gen(x)
        def from_call
          {{x}}
        end
      end
      gen 1
      {% for i in [1] %}
        def keep_{{i}}; end
      {% end %}
      CR
    call_new = call_old.sub("gen 1", "gen 2")
    map2, builder2, ids2, trees2 = build_in_memory({path => call_old}, [path])
    fid2 = ids2[path]
    new_call_tree = Items::Lower.lower(parser.parse(call_new))
    trees2[fid2].structural_fingerprint.should eq new_call_tree.structural_fingerprint
    builder2.try_update_in_place(map2, fid2, trees2[fid2], new_call_tree, call_new).should be_true
    prog(map2, "keep_1").size.should eq 1
    map2.expansions.for_file(fid2).find { |e| e.macro_name == "gen" }.not_nil!.text.should contain("2")
  end

  it "shifts an inline-macro expansion when a body edit above it moves the macro" do
    path = "/proj/main.cr"
    old_src = <<-CR
      macro gen
        def from_call; end
      end
      gen
      def preamble
        marker
      end
      {% for i in [1] %}
        def moved_{{i}}; end
      {% end %}
      CR
    new_src = old_src.sub("marker", "marker1234")
    map, _, ids, trees = build_in_memory({path => old_src}, [path])
    fid = ids[path]
    old_tree = trees[fid]
    new_tree = Items::Lower.lower(Syntax::Parser.new.parse(new_src))
    delta = new_tree.inline_macros.first.range.start.to_i64 - old_tree.inline_macros.first.range.start.to_i64
    delta.should eq 4

    gen_exp = map.expansions.for_file(fid).find { |e| e.macro_name == "gen" }.not_nil!
    for_exp = map.expansions.for_file(fid).find { |e| e.macro_name == "{% for %}" }.not_nil!
    gen_start = gen_exp.call_range.start
    for_start = for_exp.call_range.start
    moved_start = prog(map, "moved_1").first.item.range.start

    DefMapBuilder.shift_expansions(map, fid, old_tree, new_tree)
    gen_exp.call_range.start.should eq gen_start
    for_exp.call_range.start.should eq for_start + delta.to_u32
    prog(map, "moved_1").first.item.range.start.should eq moved_start + delta.to_u32
  end
end

describe "early cutoff purity" do
  it "rejects reflection-dependent and skip_file edits, and still accepts a plain DSL block" do
    path = "/proj/main.cr"
    parser = Syntax::Parser.new

    reflect_old = <<-CR
      macro snap(&block)
        def generated
          {% if @type.has_method?(:late) %}
            LATE_BODY
          {% else %}
            EARLY_BODY
          {% end %}
        end
      end

      class C
        snap do
          BLOCK_ONE
        end
        def late; end
      end
      CR
    map, builder, ids, trees = build_in_memory({path => reflect_old}, [path])
    fid = ids[path]
    exp = map.expansions.for_file(fid).find { |e| e.macro_name == "snap" }.not_nil!
    exp.pure?.should be_false
    exp.text.should contain("EARLY_BODY")
    exp.text.should_not contain("LATE_BODY")
    reflect_new = reflect_old.sub("BLOCK_ONE", "BLOCK_TWO")
    new_tree = Items::Lower.lower(parser.parse(reflect_new))
    trees[fid].structural_fingerprint.should eq new_tree.structural_fingerprint
    trees[fid].fingerprint.should_not eq new_tree.fingerprint
    builder.try_update_in_place(map, fid, trees[fid], new_tree, reflect_new).should be_false
    exp.text.should contain("EARLY_BODY")
    exp.text.should_not contain("LATE_BODY")

    gate_old = <<-CR
      macro gate(x)
        {% skip_file if x %}
      end
      gate(false)
      def after; end
      CR
    map_g, builder_g, ids_g, trees_g = build_in_memory({path => gate_old}, [path])
    fid_g = ids_g[path]
    gate = map_g.expansions.for_file(fid_g).find { |e| e.macro_name == "gate" }.not_nil!
    gate.pure?.should be_true
    gate.skipped_file?.should be_false
    prog(map_g, "after").size.should eq 1
    gate_new = gate_old.sub("gate(false)", "gate(true)")
    gate_tree = Items::Lower.lower(parser.parse(gate_new))
    trees_g[fid_g].structural_fingerprint.should eq gate_tree.structural_fingerprint
    builder_g.try_update_in_place(map_g, fid_g, trees_g[fid_g], gate_tree, gate_new).should be_false
    prog(map_g, "after").size.should eq 1

    dsl_old = <<-CR
      macro node(name, &block)
        class {{name}}
          {{yield}}
        end
      end
      node MyNode do
        def foo
          MARKER
        end
      end
      CR
    map_d, builder_d, ids_d, trees_d = build_in_memory({path => dsl_old}, [path])
    fid_d = ids_d[path]
    node = map_d.expansions.for_file(fid_d).find { |e| e.macro_name == "node" }.not_nil!
    node.pure?.should be_true
    node.skipped_file?.should be_false
    dsl_new = dsl_old.sub("MARKER", "MARKER2")
    dsl_tree = Items::Lower.lower(parser.parse(dsl_new))
    trees_d[fid_d].structural_fingerprint.should eq dsl_tree.structural_fingerprint
    builder_d.try_update_in_place(map_d, fid_d, trees_d[fid_d], dsl_tree, dsl_new).should be_true
    node.text.should contain("MARKER2")
    my_node = map_d.lookup_path("MyNode").not_nil!
    map_d.lookup_member(my_node, "foo").size.should eq 1
  end
end

describe "conditional type-body include and extend" do
  it "skips a false flag guard and applies only the taken branch of a reflection if" do
    src = <<-CR
      module A
        macro included
          FROM_A = 1
        end
      end
      module B
        macro included
          FROM_B = 1
        end
      end
      class Flagged
        {% if flag?(:absent) %}
          include A
        {% end %}
      end
      class Reflected
        {% if @type.class? %}
          include A
        {% else %}
          include B
        {% end %}
      end
      module NotClass
        {% if @type.class? %}
          include A
        {% else %}
          include B
        {% end %}
      end
      class WithFlag
        {% if flag?(:linux) %}
          include A
        {% end %}
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], flags: Set{"linux"})

    flagged = map.lookup_path("Flagged").not_nil!
    map[flagged].include_refs.should be_empty
    mem(map, "Flagged", "FROM_A").should be_empty

    reflected = map.lookup_path("Reflected").not_nil!
    map[reflected].include_refs.map(&.[0]).should eq ["A"]
    mem(map, "Reflected", "FROM_A").size.should eq 1
    mem(map, "Reflected", "FROM_B").should be_empty

    not_class = map.lookup_path("NotClass").not_nil!
    map[not_class].include_refs.map(&.[0]).should eq ["B"]
    mem(map, "NotClass", "FROM_B").size.should eq 1
    mem(map, "NotClass", "FROM_A").should be_empty

    with_flag = map.lookup_path("WithFlag").not_nil!
    map[with_flag].include_refs.map(&.[0]).should eq ["A"]
    mem(map, "WithFlag", "FROM_A").size.should eq 1
  end
end

describe "inline and hook type-body lowering" do
  it "lowers ivars, assigned origins, forward_missing_to, and enum members" do
    src = <<-CR
      class InlineHost
        {% for i in [1] %}
          @x : Int32 = 1
          @@c : String
          def f
            @y = 2
          end
          def initialize(@z : Bool)
          end
          forward_missing_to @inner
        {% end %}
      end

      enum InlineColor
        {% for n in [1] %}
          Red
        {% end %}
      end

      module Plug
        macro included
          @x : Int32 = 1
          @@c : String
          def f
            @y = 2
          end
          def initialize(@z : Bool)
          end
          forward_missing_to @inner
        end
      end
      class HookHost
        include Plug
      end

      enum HookColor
        macro finished
          Blue
        end
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])

    {"InlineHost", "HookHost"}.each do |type_name|
      id = map.lookup_path(type_name).not_nil!
      map.lookup_member(id, "@x").first.item.detail.should eq "Int32"
      map.lookup_member(id, "@@c").first.item.detail.should eq "String"
      y = map.lookup_member(id, "@y").first.item
      y.origin.assigned?.should be_true
      y.detail.should eq "2"
      z = map.lookup_member(id, "@z").first.item
      z.origin.param?.should be_true
      z.detail.should eq ": Bool"
      missing = map.lookup_member(id, "method_missing").first.item
      missing.detail.should eq "@inner"
    end

    inline_color = map.lookup_path("InlineColor").not_nil!
    map.lookup_member(inline_color, "Red").size.should eq 1
    hook_color = map.lookup_path("HookColor").not_nil!
    map.lookup_member(hook_color, "Blue").size.should eq 1
  end
end

describe "hook expansion range shifts" do
  it "resizes an inherited hook anchor when the class start does not move" do
    path = "/proj/main.cr"
    source = <<-CR
      class Base
        macro inherited
          def from_base; end
        end
      end
      class Child < Base
      end
      CR
    map, _, ids, trees = build_in_memory({path => source}, [path])
    file = ids[path]
    edited = source.sub("class Child < Base\n", "class Child < Base\n  # Body comment.\n")
    new_tree = Items::Lower.lower(Syntax::Parser.new.parse(edited))
    exp = map.expansions.for_file(file).find! { |e| e.macro_name == "inherited" }
    original = exp.call_range
    expected = new_tree.items.find! { |item| item.name == "Child" }.range
    expected.start.should eq original.start
    expected.end.should be > original.end
    DefMapBuilder.shift_expansions(map, file, trees[file], new_tree)
    exp.call_range.should eq expected
    exp.span_map.call_range.should eq expected
    exp.root_items.first.range.should eq expected
    exp.root_items.first.name_range.should eq expected
  end

  it "shifts inherited, included, and method_added expansions with the trigger" do
    path = "/proj/main.cr"
    parser = Syntax::Parser.new

    inherited = <<-CR
      class Base
        macro inherited
          def from_base
            1
          end
        end
      end
      class Sub < Base
      end
      CR
    map, _, ids, trees = build_in_memory({path => inherited}, [path])
    fid = ids[path]
    padded = "# pad\n" + inherited
    new_tree = Items::Lower.lower(parser.parse(padded))
    old_sub = trees[fid].items.find! { |it| it.name == "Sub" }
    new_sub = new_tree.items.find! { |it| it.name == "Sub" }
    delta = new_sub.range.start.to_i64 - old_sub.range.start.to_i64
    delta.should be > 0
    exp = map.expansions.for_file(fid).find! { |e| e.macro_name == "inherited" }
    sub_id = map.lookup_path("Sub").not_nil!
    old_call = exp.call_range.start
    old_item = map.lookup_member(sub_id, "from_base").first.item.range.start
    DefMapBuilder.shift_expansions(map, fid, trees[fid], new_tree)
    exp.call_range.start.should eq old_call + delta.to_u32
    map.lookup_member(sub_id, "from_base").first.item.range.start.should eq old_item + delta.to_u32

    included = <<-CR
      module M
        macro included
          def from_mod
            1
          end
        end
      end
      class C
        include M
      end
      CR
    map_i, _, ids_i, trees_i = build_in_memory({path => included}, [path])
    fid_i = ids_i[path]
    moved_include = included.sub("  include M", "\n  include M")
    new_inc = Items::Lower.lower(parser.parse(moved_include))
    old_c = trees_i[fid_i].items.find! { |it| it.name == "C" }
    new_c = new_inc.items.find! { |it| it.name == "C" }
    new_c.range.start.should eq old_c.range.start
    inc_delta = new_c.mixins.first.range.start.to_i64 - old_c.mixins.first.range.start.to_i64
    inc_delta.should be > 0
    inc_exp = map_i.expansions.for_file(fid_i).find! { |e| e.macro_name == "included" }
    inc_exp.call_range.should eq old_c.mixins.first.range
    inc_start = inc_exp.call_range.start
    c_id = map_i.lookup_path("C").not_nil!
    inc_item = map_i.lookup_member(c_id, "from_mod").first.item.range.start
    DefMapBuilder.shift_expansions(map_i, fid_i, trees_i[fid_i], new_inc)
    inc_exp.call_range.start.should eq inc_start + inc_delta.to_u32
    map_i.lookup_member(c_id, "from_mod").first.item.range.start.should eq inc_item + inc_delta.to_u32

    added = <<-CR
      class Host
        macro method_added(method)
          def saw_{{method.name.id}}
            1
          end
        end
        def alpha
          1
        end
      end
      CR
    map_a, _, ids_a, trees_a = build_in_memory({path => added}, [path])
    fid_a = ids_a[path]
    moved_def = added.sub("\n  def alpha", "\n\n  def alpha")
    new_added = Items::Lower.lower(parser.parse(moved_def))
    old_host = trees_a[fid_a].items.find! { |it| it.name == "Host" }
    new_host = new_added.items.find! { |it| it.name == "Host" }
    new_host.range.start.should eq old_host.range.start
    old_alpha = old_host.children.find! { |it| it.name == "alpha" }
    new_alpha = new_host.children.find! { |it| it.name == "alpha" }
    add_delta = new_alpha.range.start.to_i64 - old_alpha.range.start.to_i64
    add_delta.should eq 1
    add_exp = map_a.expansions.for_file(fid_a).find! { |e| e.macro_name == "method_added" }
    add_exp.call_range.should eq old_alpha.range
    add_start = add_exp.call_range.start
    DefMapBuilder.shift_expansions(map_a, fid_a, trees_a[fid_a], new_added)
    add_exp.call_range.start.should eq add_start + add_delta.to_u32
  end

  it "shifts caller segments and leaves an unmoved same-file macro def in place" do
    path = "/proj/main.cr"
    old_src = <<-CR
      macro gen
        def from_macro
          {{ 1 }}
        end
      end
      def between
        1
      end
      gen
      CR
    new_src = old_src.sub("def between\n  1\nend", "def between\n  1\n  2\nend")
    map, _, ids, trees = build_in_memory({path => old_src}, [path])
    fid = ids[path]
    parser = Syntax::Parser.new
    new_tree = Items::Lower.lower(parser.parse(new_src))
    old_macro = trees[fid].items.find! { |it| it.kind.macro? && it.name == "gen" }
    new_macro = new_tree.items.find! { |it| it.kind.macro? && it.name == "gen" }
    new_macro.range.start.should eq old_macro.range.start
    old_call = trees[fid].macro_calls.find! { |c| c.name == "gen" }
    new_call = new_tree.macro_calls.find! { |c| c.name == "gen" }
    delta = new_call.range.start.to_i64 - old_call.range.start.to_i64
    delta.should be > 0

    exp = map.expansions.for_file(fid).find! { |e| e.macro_name == "gen" }
    macro_before = exp.span_map.segments.select(&.kind.macro_def?).map { |s| {s.file, s.src_start, s.src_end} }
    caller_before = exp.span_map.segments.reject(&.kind.macro_def?).map { |s| {s.src_start, s.src_end} }
    caller_before.should_not be_empty
    call_before = exp.call_range.start
    DefMapBuilder.shift_expansions(map, fid, trees[fid], new_tree)
    exp.span_map.segments.select(&.kind.macro_def?).map { |s| {s.file, s.src_start, s.src_end} }.should eq macro_before
    exp.call_range.start.should eq call_before + delta.to_u32
    exp.span_map.segments.reject(&.kind.macro_def?).each_with_index do |seg, i|
      seg.src_start.should eq caller_before[i][0] + delta.to_u32
      seg.src_end.should eq caller_before[i][1] + delta.to_u32
    end
  end

  it "gives a synthesized macro valid span coordinates in the defining file" do
    path = "/proj/main.cr"
    src = <<-CR
      macro make
        macro gen_b
          def from_b
            1
          end
        end
      end
      make
      gen_b
      CR
    map, _, ids, _ = build_in_memory({path => src}, [path])
    fid = ids[path]
    exp = map.expansions.for_file(fid).find! { |e| e.macro_name == "gen_b" }
    exp.macro_site.item.expansion.should_not be_nil
    macro_def_segs = exp.span_map.segments.select(&.kind.macro_def?)
    macro_def_segs.should_not be_empty
    exp.span_map.segments.each do |seg|
      seg.src_end.should be <= src.bytesize
      seg.file.should eq fid
    end
    macro_def_segs.each do |seg|
      TextRange.new(seg.src_start, seg.src_end).should eq exp.macro_site.item.range
    end
    prog(map, "from_b").size.should eq 1
  end
end

describe "DefMapBuilder macro evaluator parity" do
  it "forwards typed ArrayLiteral values across macro calls without extra parens" do
    path = "/proj/main.cr"
    src = <<-CR
      class Model
        COLUMNS = [{name: :email, type: String}] of Nil

        macro forward_cols
          consume_cols({{ COLUMNS }})
        end

        macro consume_cols(columns)
          {% for col in columns %}
            def {{ col[:name].id }} : {{ col[:type] }}
            end
          {% end %}
        end

        forward_cols
      end
      CR
    map, _, _, _ = build_in_memory({path => src}, [path])
    methods = mem(map, "Model", "email")
    methods.size.should eq 1
    methods.first.item.signature.not_nil!.return_type.should eq "String"
  end

  it "keeps MacroId return type when transforming @type.name in declarations" do
    path = "/proj/main.cr"
    src = <<-CR
      class MyTask
        macro gen
          def self.task_name : String
            "{{ @type.name.gsub(/::/, ".").underscore }}"
          end
        end
        gen
      end
      CR
    map, _, ids, _ = build_in_memory({path => src}, [path])
    fid = ids[path]
    methods = mem(map, "MyTask", "self.task_name")
    methods.size.should eq 1
    methods.first.item.signature.not_nil!.receiver.should eq "self"
    methods.first.item.signature.not_nil!.return_type.should eq "String"
    exp = map.expansions.for_file(fid).find! { |e| e.macro_name == "gen" }
    exp.text.should contain %("my_task")
  end

  it "expands declarations using &. with arguments, index chains, and command-style is_a?" do
    path = "/proj/main.cr"
    src = <<-CR
      macro add_route(path)
        {% parts = path.split('/').reject(&.empty?) %}
        {% params = parts.select(&.starts_with?(':')) %}
        {% for p in params %}
          def param_{{ p[1..].id }} : String
            ""
          end
        {% end %}
      end

      macro check_cols(cols)
        {% if cols.map(&.[:name].stringify).includes?(":updated_at") %}
          def has_updated_at : Bool
            true
          end
        {% end %}
      end

      class Router
        add_route("/users/:id")
        check_cols([{name: :updated_at}])

        macro method_added(method)
          {% raise "missing type" if method.args.any? &.restriction.is_a?(Nop) %}
          def {{ method.name.id }}_checked : Bool
            true
          end
        end

        def find_user(id : Int32) : String
          ""
        end

        def bad_memo(x) : String
          ""
        end
      end
      CR
    map, _, _, _ = build_in_memory({path => src}, [path])
    mem(map, "Router", "param_id").size.should eq 1
    mem(map, "Router", "has_updated_at").size.should eq 1
    mem(map, "Router", "find_user_checked").size.should eq 1
    mem(map, "Router", "bad_memo_checked").should be_empty
  end

  it "expands macro calls with plain and interpolated heredoc arguments" do
    path = "/proj/main.cr"
    src = <<-CR
      class Task
        macro help_message(help_text)
          def self.task_help_message : String
            {{ help_text }}
          end
        end

        macro pair(a, b)
          def self.first_doc : String
            {{ a }}
          end
          def self.second_doc : String
            {{ b }}
          end
        end

        help_message <<-TEXT
          hello world
        TEXT

        private pair <<-A, <<-B
          alpha
        A
          beta
        B
      end

      class AvramTask
        def self.task_summary : String
          "Drop, recreate, and run migrations."
        end

        macro help_message(help_text)
          def self.task_help_message : String
            {{ help_text }}
          end
        end

        help_message <<-TEXT
          \#{task_summary}

          Example:

            lucky db.reset

        TEXT
      end
      CR
    map, _, ids, _ = build_in_memory({path => src}, [path])
    fid = ids[path]

    task_help = mem(map, "Task", "self.task_help_message")
    task_help.size.should eq 1
    task_help.first.item.signature.not_nil!.return_type.should eq "String"
    mem(map, "Task", "self.first_doc").size.should eq 1
    mem(map, "Task", "self.second_doc").size.should eq 1
    mem(map, "Task", "self.first_doc").first.item.visibility.should eq Items::Visibility::Private

    avram_help = mem(map, "AvramTask", "self.task_help_message")
    avram_help.size.should eq 1
    exps = map.expansions.for_file(fid)
    avram_exp = exps.find! { |e| e.macro_name == "help_message" && e.text.includes?("task_summary") }
    avram_exp.text.should contain %("  \#{task_summary}\\n\\n  Example:\\n\\n    lucky db.reset\\n")
    call_line = src.byte_index("help_message <<-TEXT\n    \#{task_summary}").not_nil!
    call_end = src.byte_index("help_message <<-TEXT", call_line).not_nil! + "help_message <<-TEXT".bytesize
    avram_exp.span_map.call_range.should eq TextRange.new(call_line.to_u32, call_end.to_u32)
  end

  it "invalidates fingerprint and updates heredoc expansions in place and with warm cache" do
    path = "/proj/main.cr"
    old_src = <<-CR
      class Task
        macro help_message(help_text)
          def self.task_help_message : String
            {{ help_text }}
          end
        end

        help_message <<-TEXT
          hello old
        TEXT
      end
      CR
    new_src = old_src.sub("hello old", "hello new")

    parser = Syntax::Parser.new
    old_tree = Items::Lower.lower(parser.parse(old_src))
    new_tree = Items::Lower.lower(parser.parse(new_src))
    old_tree.fingerprint.should_not eq new_tree.fingerprint
    old_tree.items.first.macro_calls.first.text_hash.should_not eq new_tree.items.first.macro_calls.first.text_hash

    cache = ExpansionCache.new
    map, builder, ids, trees = build_in_memory({path => old_src}, [path], cache: cache)
    fid = ids[path]
    map.expansions.for_file(fid).first.text.should contain "hello old"

    builder.try_update_in_place(map, fid, trees[fid], new_tree, new_src).should be_true
    map.expansions.for_file(fid).first.text.should contain "hello new"

    map2, _, ids2, _ = build_in_memory({path => new_src}, [path], cache: cache)
    map2.expansions.for_file(ids2[path]).first.text.should contain "hello new"
  end

  # Leading doc comments inside parameterless macros and finished hooks (#31).
  it "preserves leading doc comments inside parameterless macros and finished hooks" do
    path = "/proj/main.cr"
    src = <<-CR
      class Habitat
        macro finished
          # Raises an error when a required setting is missing.
          #
          # More details.
          def self.raise_if_missing_settings! : Nil
          end
        end

        macro m_doc
          # Attached doc
          def self.with_doc : Int32
            1
          end
        end

        macro m_blank
          # Detached comment

          def self.without_doc : Int32
            2
          end
        end

        macro m_header # header comment
          def self.header_only : Int32
            3
          end
        end

        m_doc
        m_blank
        m_header
      end
      CR
    map, _, _, _ = build_in_memory({path => src}, [path])

    habitat_def = mem(map, "Habitat", "self.raise_if_missing_settings!")
    habitat_def.size.should eq 1
    habitat_def.first.item.doc.should eq "Raises an error when a required setting is missing.\n\nMore details."

    with_doc = mem(map, "Habitat", "self.with_doc")
    with_doc.size.should eq 1
    with_doc.first.item.doc.should eq "Attached doc"

    without_doc = mem(map, "Habitat", "self.without_doc")
    without_doc.size.should eq 1
    without_doc.first.item.doc.should be_nil

    header_only = mem(map, "Habitat", "self.header_only")
    header_only.size.should eq 1
    header_only.first.item.doc.should be_nil
  end
end

# Compile-time constant container accumulation (#32).
describe "compile-time constant container mutation persistence" do
  it "persists array accumulators across column calls and finished/finalize macros (Avram pattern)" do
    path = "/proj/main.cr"
    src = <<-CR
      class Model
        macro inherited
          COLUMNS = [] of Nil
        end

        macro column(decl)
          {% COLUMNS << {name: decl.var, type: decl.type} %}
        end

        macro finalize_columns
          {% if COLUMNS.empty? %}
            {% raise "must declare at least one column" %}
          {% end %}
          {% for col in COLUMNS %}
            def {{ col[:name] }} : {{ col[:type] }}
              @{{ col[:name] }}.not_nil!
            end
          {% end %}
        end
      end

      class User < Model
        column email : String
        column age : Int32
        finalize_columns
      end
      CR
    map, _, _, _ = build_in_memory({path => src}, [path])
    mem(map, "User", "email").size.should eq 1
    mem(map, "User", "email").first.item.signature.not_nil!.return_type.should eq "String"
    mem(map, "User", "age").size.should eq 1
    mem(map, "User", "age").first.item.signature.not_nil!.return_type.should eq "Int32"
  end

  it "persists cross-type TypeNode accumulators through macro finished (Habitat pattern)" do
    path = "/proj/main.cr"
    src = <<-CR
      class Habitat
        TYPES_WITH_HABITAT = [] of Nil

        module SettingsHelpers
          macro included
            {% Habitat::TYPES_WITH_HABITAT << @type %}
          end

          macro setting(decl)
            {% HABITAT_SETTINGS << decl %}
          end
        end

        macro create
          include Habitat::SettingsHelpers
          HABITAT_SETTINGS = [] of Nil

          class HabitatSettings
          end

          def self.settings
            HabitatSettings
          end

          {{ yield }}

          macro finished
            Habitat.create_settings_methods(\\{{ @type }})
          end
        end

        macro create_settings_methods(type)
          {% type = type.resolve %}
          class HabitatSettings
            {% for decl in type.constant(:HABITAT_SETTINGS) %}
              def self.{{ decl.var }} : {{ decl.type }}
                raise "unset"
              end
            {% end %}

            def self.to_h
              {
                {% for decl in type.constant(:HABITAT_SETTINGS) %}
                  "{{ decl.var.id }}": {{ decl.var }},
                {% end %}
              }
            end
          end
        end

        macro finished
          def self.raise_if_missing_settings! : Nil
            {% for type in TYPES_WITH_HABITAT %}
              {% for decl in type.constant(:HABITAT_SETTINGS) %}
                {{ type }}.settings.{{ decl.var }}
              {% end %}
            {% end %}
          end
        end
      end

      class MyConfig
        Habitat.create do
          setting api_key : String
          setting port : Int32
        end
      end
      CR
    map, _, _, _ = build_in_memory({path => src}, [path])
    mem(map, "MyConfig::HabitatSettings", "self.api_key").size.should eq 1
    mem(map, "MyConfig::HabitatSettings", "self.port").size.should eq 1
    mem(map, "MyConfig::HabitatSettings", "self.to_h").size.should eq 1
    mem(map, "Habitat", "self.raise_if_missing_settings!").size.should eq 1
  end

  it "persists NamedTuple and Hash accumulators across inherited inline loops and sibling classes (Lucky pattern)" do
    path = "/proj/main.cr"
    src = <<-CR
      module Routable
        ROUTE_SETTINGS = {prefix: ""}
        private NORMALIZED_ROUTES = {} of _ => _

        macro included
          macro inherited
            ROUTE_SETTINGS = {prefix: ""}

            \\{% for k, v in @type.ancestors.first.constant :ROUTE_SETTINGS %}
              \\{% ROUTE_SETTINGS[k] = v %}
            \\{% end %}
          end
        end

        macro route_prefix(p)
          {% ROUTE_SETTINGS[:prefix] = p %}
        end

        macro get(path)
          {% full = ROUTE_SETTINGS[:prefix] + path %}
          {% NORMALIZED_ROUTES[full] = @type.name %}
          def self.route_path : String
            {{ full }}
          end
        end

        macro finished
          class ::RouteRegistry
            {% for k, v in NORMALIZED_ROUTES %}
              def self.has_{{ v.underscore }} : Bool
                true
              end
            {% end %}
          end
        end
      end

      class ApiAction
        include Routable
        route_prefix "/api"
      end

      class UsersIndex < ApiAction
        get "/users"
      end

      class PostsIndex < ApiAction
        get "/posts"
      end
      CR
    map, _, _, _ = build_in_memory({path => src}, [path])
    mem(map, "UsersIndex", "self.route_path").size.should eq 1
    users_exp = map.expansions.expansions.find! { |e| e.macro_name == "get" && e.text.includes?("/users") }
    users_exp.text.should contain %("/api/users")

    mem(map, "PostsIndex", "self.route_path").size.should eq 1
    posts_exp = map.expansions.expansions.find! { |e| e.macro_name == "get" && e.text.includes?("/posts") }
    posts_exp.text.should contain %("/api/posts")

    mem(map, "RouteRegistry", "self.has_users_index").size.should eq 1
    mem(map, "RouteRegistry", "self.has_posts_index").size.should eq 1
  end

  it "rolls back partial mutations when a macro fails or emits invalid Crystal syntax" do
    path = "/proj/main.cr"
    src = <<-CR
      class Model
        COLUMNS = [] of Nil

        macro bad_raise(name)
          {% COLUMNS << name %}
          {% raise "fail" %}
        end

        macro bad_syntax(name)
          {% COLUMNS << name %}
          {{ "def (broken".id }}
        end

        macro good(name)
          {% COLUMNS << name %}
        end

        macro emit
          {% for c in COLUMNS %}
            def col_{{ c.id }}; end
          {% end %}
        end

        bad_raise :bad1
        bad_syntax :bad2
        good :ok
        emit
      end
      CR
    map, _, _, _ = build_in_memory({path => src}, [path])
    mem(map, "Model", "col_ok").size.should eq 1
    mem(map, "Model", "col_bad1").should be_empty
    mem(map, "Model", "col_bad2").should be_empty
  end

  it "keeps warm ExpansionCache sound and invalidates downstream readers when mutations change" do
    path = "/proj/main.cr"
    src1 = <<-CR
      class Model
        COLUMNS = [] of Nil

        macro column(name)
          {% COLUMNS << name %}
        end

        macro emit
          {% for c in COLUMNS %}
            def {{ c.id }}; end
          {% end %}
        end

        column :email
        emit
      end
      CR
    src2 = src1.sub("column :email", "column :username")

    cache = ExpansionCache.new
    map1, _, _, _ = build_in_memory({path => src1}, [path], cache: cache)
    mem(map1, "Model", "email").size.should eq 1
    hits_before = cache.hits

    # Identical warm rebuild: `emit` hits cache, `column` re-runs and commits :email
    map_warm, _, _, _ = build_in_memory({path => src1}, [path], cache: cache)
    mem(map_warm, "Model", "email").size.should eq 1
    cache.hits.should be > hits_before

    # Edited mutating call: `emit` misses cache due to new `value_digest` and emits `username`
    map2, _, _, _ = build_in_memory({path => src2}, [path], cache: cache)
    mem(map2, "Model", "email").should be_empty
    mem(map2, "Model", "username").size.should eq 1
  end

  it "rejects try_update_in_place for mutating calls and edits that introduce mutations" do
    path = "/proj/main.cr"
    parser = Syntax::Parser.new

    mut_old = <<-CR
      class Model
        COLUMNS = [] of Nil
        macro column(name)
          {% COLUMNS << name %}
        end
        macro emit
          {% for c in COLUMNS %}
            def {{ c.id }}; end
          {% end %}
        end
        column :email
        emit
      end
      CR
    mut_new = mut_old.sub("column :email", "column :username")
    map, builder, ids, trees = build_in_memory({path => mut_old}, [path])
    fid = ids[path]
    new_tree = Items::Lower.lower(parser.parse(mut_new))
    trees[fid].structural_fingerprint.should eq new_tree.structural_fingerprint
    builder.try_update_in_place(map, fid, trees[fid], new_tree, mut_new).should be_false

    # Previously read-only call edited to mutate a constant: must return false and leave DefMap clean
    intro_old = <<-CR
      class Box
        ITEMS = [] of Nil
        macro reg(do_add)
          {% if do_add %}
            {% ITEMS << :added %}
          {% end %}
          def ping; end
        end
        reg false
      end
      CR
    intro_new = intro_old.sub("reg false", "reg true")
    map_i, builder_i, ids_i, trees_i = build_in_memory({path => intro_old}, [path])
    fid_i = ids_i[path]
    new_tree_i = Items::Lower.lower(parser.parse(intro_new))
    trees_i[fid_i].structural_fingerprint.should eq new_tree_i.structural_fingerprint
    builder_i.try_update_in_place(map_i, fid_i, trees_i[fid_i], new_tree_i, intro_new).should be_false
    map_i.constant_values.empty?.should be_true
  end
end

# Composite type resolution (#33).
describe "nilable, union, alias, and instantiated generic resolution" do
  it "expands Lucky param declarations with nilable primitives and generic arrays" do
    path = "/proj/main.cr"
    src = <<-CR
      class Object; end
      struct Value < Object; end
      struct Nil < Value; end
      struct Int64 < Value; end
      class String; end
      class Array(T); end

      class Action
        macro param(decl)
          {% is_nilable = decl.type.resolve.nilable? %}
          {% base_type = is_nilable ? decl.type.types.first : decl.type %}
          {% is_array = base_type.is_a?(Generic) %}
          {% elem = is_array ? base_type.type_vars.first : base_type %}
          def {{ decl.var }} : {{ decl.type }}
            {% if is_nilable %}nil{% else %}raise ""{% end %}
          end
          def elem_{{ decl.var }} : {{ elem }}
            raise ""
          end
        end

        param page : Int64?
        param tags : Array(String)?
        param name : String
      end
      CR

    map, _, _, _ = build_in_memory({path => src}, [path])
    page = mem(map, "Action", "page").first
    page.item.signature.not_nil!.return_type.should eq "Int64?"
    tags = mem(map, "Action", "tags").first
    tags.item.signature.not_nil!.return_type.should eq "Array(String)?"
    elem_tags = mem(map, "Action", "elem_tags").first
    elem_tags.item.signature.not_nil!.return_type.should eq "String"
    name = mem(map, "Action", "name").first
    name.item.signature.not_nil!.return_type.should eq "String"
    map.stats.failed.should eq 0
  end

  it "expands Avram add chains (nilable? -> union_types -> < Array -> type_vars.first)" do
    path = "/proj/main.cr"
    src = <<-CR
      class Object; end
      struct Value < Object; end
      struct Nil < Value; end
      struct Int32 < Value; end
      class String; end
      class Array(T); end

      class AlterTable
        macro add(type_decl)
          {% type = type_decl.type.resolve %}
          {% nilable = false %}
          {% array = false %}
          {% if type.nilable? %}
            {% type = type.union_types.reject(&.==(Nil)).first %}
            {% nilable = true %}
          {% end %}
          {% if type < Array %}
            {% type = type.type_vars.first %}
            {% array = true %}
          {% end %}
          def col_{{ type_decl.var }}_info : String
            "{{ type.name }}|nilable={{ nilable }}|array={{ array }}"
          end
        end

        add tags : Array(String)?
        add count : Int32?
        add title : String
      end
      CR

    map, _, _, _ = build_in_memory({path => src}, [path])
    mem(map, "AlterTable", "col_tags_info").size.should eq 1
    mem(map, "AlterTable", "col_count_info").size.should eq 1
    mem(map, "AlterTable", "col_title_info").size.should eq 1
    exp_tags = map.expansions.expansions.find { |e| e.text.includes?("col_tags_info") }.not_nil!
    exp_tags.text.should contain("String|nilable=true|array=true")
    exp_count = map.expansions.expansions.find { |e| e.text.includes?("col_count_info") }.not_nil!
    exp_count.text.should contain("Int32|nilable=true|array=false")
    exp_title = map.expansions.expansions.find { |e| e.text.includes?("col_title_info") }.not_nil!
    exp_title.text.should contain("String|nilable=false|array=false")
    map.stats.failed.should eq 0
  end

  it "expands union/recursive aliases and invalidates ExpansionCache when alias target changes" do
    alias_path = "/proj/types.cr"
    main_path = "/proj/main.cr"
    alias_src1 = <<-CR
      class Object; end
      struct Value < Object; end
      struct Nil < Value; end
      struct Int32 < Value; end
      struct Bool < Value; end
      class String; end
      class Array(T); end
      alias JsonVal = String | Int32 | Nil
      alias Int32Array = Int32? | Array(Int32Array)
      CR
    alias_src2 = alias_src1.sub("alias JsonVal = String | Int32 | Nil", "alias JsonVal = String | Bool | Nil")
    main_src = <<-CR
      require "./types"

      class Handler
        macro emit_union(u)
          {% resolved = u.resolve %}
          {% if resolved.nilable? %}
            {% for t in resolved.union_types %}
              {% if t != Nil %}
                def handle_{{ t.name.downcase }}(v : {{ t }}); end
              {% end %}
            {% end %}
          {% end %}
        end

        macro emit_rec
          {% if Int32Array.resolve.nilable? %}
            {% for t in Int32Array.resolve.union_types %}
              {% if t == Int32 %}
                def rec_int; end
              {% elsif t != Nil %}
                def rec_arr; end
              {% end %}
            {% end %}
          {% end %}
        end

        emit_union(JsonVal)
        emit_rec
      end
      CR

    cache = ExpansionCache.new
    map1, _, _, _ = build_in_memory({alias_path => alias_src1, main_path => main_src}, [main_path], cache: cache)
    mem(map1, "Handler", "handle_int32").size.should eq 1
    mem(map1, "Handler", "handle_string").size.should eq 1
    mem(map1, "Handler", "rec_int").size.should eq 1
    mem(map1, "Handler", "rec_arr").size.should eq 1

    # Editing alias target in types.cr must invalidate PathRead and re-expand Handler
    map2, _, _, _ = build_in_memory({alias_path => alias_src2, main_path => main_src}, [main_path], cache: cache)
    mem(map2, "Handler", "handle_int32").should be_empty
    mem(map2, "Handler", "handle_bool").size.should eq 1
    mem(map2, "Handler", "handle_string").size.should eq 1
  end
end

describe "DefMapBuilder macro-expression call arguments" do
  it "evaluates {{ ... }} arguments in the caller's scope (Habitat pattern)" do
    habitat_src = <<-'CR'
      class Object; end
      class Reference < Object; end
      struct Value < Object; end
      struct Nil < Value; end
      struct Int32 < Value; end
      class String < Reference; end
      struct Proc(*T, R) < Value; end

      class Habitat
        TYPES_WITH_HABITAT = [] of Nil

        macro track(type)
          {% TYPES_WITH_HABITAT << type %}
        end

        macro finished
          def self.raise_if_missing_settings!
            {% for type in TYPES_WITH_HABITAT %}
              {% for setting in type.constant(:HABITAT_SETTINGS) %}
                {% if !setting[:decl].type.is_a?(Union) ||
                        (setting[:decl].type.is_a?(Union) && !setting[:decl].type.types.any? { |t| (t.is_a?(ProcNotation) || t.is_a?(Generic)) ? false : t.names.includes?(Nil.id) }) %}
                  if {{ type }}.settings.{{ setting[:decl].var }}?.nil?
                    raise "{{ setting[:decl].var }}"
                  end
                {% end %}
              {% end %}
            {% end %}
          end
        end

        macro create
          Habitat.track(\{{ @type }})
          HABITAT_SETTINGS = [] of Nil
          macro setting(decl, example = nil)
            \{% HABITAT_SETTINGS << {decl: decl, example: example} %}
          end
          def self.settings; self; end
          {{ yield }}
        end
      end
      CR
    main_src = <<-CR
      require "./habitat"

      class MyServer
        Habitat.create do
          setting required_str : String
          setting opt_str : String?
          setting opt_proc : (Int32 -> Int32)?
        end
      end
      CR
    map, _, _, _ = build_in_memory(
      {"/proj/habitat.cr" => habitat_src, "/proj/main.cr" => main_src},
      ["/proj/main.cr"],
    )
    map.stats.failed.should eq 0
    raised = mem(map, "Habitat", "self.raise_if_missing_settings!")
    raised.size.should eq 1
    exp = map.expansions.expansions.find { |e| e.text.includes?("raise_if_missing_settings!") }.not_nil!
    exp.text.should contain(%(raise "required_str"))
    exp.text.should_not contain(%(raise "opt_str"))
    exp.text.should_not contain(%(raise "opt_proc"))
  end

  it "evaluates {{ ... }} in positional, named, and container args and caches per caller scope" do
    src = <<-CR
      class Box
        macro show(a, b, items, c = nil)
          def info_{{a.name.downcase.id}} : String
            "{{a.name.id}}_{{b}}_{{items.first.name.id}}_{{c.id}}"
          end
        end
      end

      class CallerA
        Box.show({{ @type }}, {{ 1 + 2 }}, items: [{{ @type }}], c: {{ "hi" }})
      end

      class CallerB
        Box.show({{ @type }}, {{ 1 + 2 }}, items: [{{ @type }}], c: {{ "hi" }})
      end
      CR
    cache = ExpansionCache.new
    2.times do
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], cache: cache)
      map.stats.failed.should eq 0
      mem(map, "CallerA", "info_callera").size.should eq 1
      mem(map, "CallerB", "info_callerb").size.should eq 1
      exp_a = map.expansions.expansions.find { |e| e.text.includes?("info_callera") }.not_nil!
      exp_b = map.expansions.expansions.find { |e| e.text.includes?("info_callerb") }.not_nil!
      exp_a.text.should contain("CallerA_3_CallerA_hi")
      exp_b.text.should contain("CallerB_3_CallerB_hi")
    end
  end
end

describe "DefMapBuilder incremental non-macro calls and nested DSL blocks" do
  it "skips rebuild when adding, editing, or removing non-macro constant-receiver calls" do
    initial = <<-CR
      class UserQuery
        def self.new : self
          allocate
        end

        def email : self
          self
        end
      end

      macro make(name)
        class {{name}}; end
      end

      make A
      CR

    with_temp_project({
      "shard.yml"  => "name: non_macro\ntargets:\n  non_macro:\n    main: src/app.cr\n",
      "src/app.cr" => initial,
    }) do |root|
      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      idx = Workspace::Index.new(proj, vfs)
      idx.load(workers: 1)

      map = idx.def_map
      idx.rebuilds.should eq 1
      map.lookup_path("A").should_not be_nil

      app_path = File.join(root, "src/app.cr")
      uri = VFS.uri_for(app_path)
      state = vfs.open(uri, initial, 1)
      idx.update(state).should be_false

      old_a_call = map.expansions.for_file(state.id).find!(&.macro_name.== "make").call_range

      # Edit 1: add `UserQuery.new` before `make A` -> 0 rebuilds, `make A` shifts down.
      prefix = "UserQuery.new\n"
      e1_text = initial.sub("make A", "#{prefix}make A")
      edit1 = vfs.change(uri, 2, [{nil, nil, e1_text}], PositionEncoding::UTF16)
      idx.update(edit1).should be_false
      idx.rebuilds.should eq 1
      new_a_call = map.expansions.for_file(state.id).find!(&.macro_name.== "make").call_range
      new_a_call.start.should eq old_a_call.start + prefix.bytesize

      # Edit 2: edit `UserQuery.new` -> `UserQuery.new.email` -> 0 rebuilds.
      e2_text = e1_text.sub("UserQuery.new", "UserQuery.new.email")
      edit2 = vfs.change(uri, 3, [{nil, nil, e2_text}], PositionEncoding::UTF16)
      idx.update(edit2).should be_false
      idx.rebuilds.should eq 1

      # Edit 3: remove `UserQuery.new.email` -> 0 rebuilds, `make A` shifts back.
      edit3 = vfs.change(uri, 4, [{nil, nil, initial}], PositionEncoding::UTF16)
      idx.update(edit3).should be_false
      idx.rebuilds.should eq 1
      map.expansions.for_file(state.id).find!(&.macro_name.== "make").call_range.should eq old_a_call

      # Edit 4: add a real macro call `make B` -> rebuilds and installs `B`.
      edit4 = vfs.change(uri, 5, [{nil, nil, "#{initial}\nmake B\n"}], PositionEncoding::UTF16)
      idx.update(edit4).should be_true
      rebuilt4 = idx.def_map
      idx.rebuilds.should eq 2
      rebuilt4.lookup_path("B").should_not be_nil

      # Edit 5: remove `make A` -> rebuilds and drops `A`.
      edit5 = vfs.change(uri, 6, [{nil, nil, edit4.text.sub("make A\n", "")}], PositionEncoding::UTF16)
      idx.update(edit5).should be_true
      rebuilt5 = idx.def_map
      idx.rebuilds.should eq 3
      rebuilt5.lookup_path("A").should be_nil
      rebuilt5.lookup_path("B").should_not be_nil
    end
  end

  it "updates nested DSL blocks in place when unchanged sibling expansions keep call text" do
    routable = <<-'CR'
      module Routable
        NORMALIZED_ROUTES = {} of Nil => Nil

        {% for http_method in [:get] %}
          macro {{ http_method.id }}(path)
            match(:{{ http_method.id }}, \{{ path }}) do
              \{{ yield }}
            end
            setup_path_aliases(:{{ http_method.id }}, \{{ path }})
          end
        {% end %}

        macro setup_path_aliases(method, path)
          def alias_ok; end
        end

        macro match(method, path)
          add_route({{ method }}, {{ path }})
          setup_call_method({{ yield }})
        end

        macro add_route(method, path)
          enforce_route_uniqueness({{ method }}, {{ path }})
          def route_ok; end
        end

        macro enforce_route_uniqueness(method, path)
          {% key = "#{method.id} #{path.id}" %}
          {% if NORMALIZED_ROUTES[key] %}
            {% raise "duplicate route" %}
          {% else %}
            {% NORMALIZED_ROUTES[key] = true %}
          {% end %}
        end

        macro setup_call_method(body)
          private def action_call_body : Int32
            {{ body }}
          end
        end
      end
      CR
    initial_action = <<-CR
      require "./routable"

      class ShowAction
        include Routable

        get "/users" do
          1
        end
      end

      class After
        def tail; end
      end
      CR

    with_temp_project({
      "shard.yml"       => "name: lucky_like\ntargets:\n  lucky_like:\n    main: src/app.cr\n",
      "src/routable.cr" => routable,
      "src/app.cr"      => initial_action,
    }) do |root|
      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      idx = Workspace::Index.new(proj, vfs)
      idx.load(workers: 1)

      map = idx.def_map
      idx.rebuilds.should eq 1
      show = map.lookup_path("ShowAction").not_nil!
      map.lookup_member(show, "action_call_body").size.should eq 1
      map.lookup_member(show, "route_ok").size.should eq 1
      map.lookup_member(show, "alias_ok").size.should eq 1

      app_path = File.join(root, "src/app.cr")
      uri = VFS.uri_for(app_path)
      state = vfs.open(uri, initial_action, 1)
      idx.update(state).should be_false

      old_body_range = map.lookup_member(show, "action_call_body").first.item.range
      old_after_range = map[map.lookup_path("After").not_nil!].sites.first.item.range

      # Edit inside `get "/users" do ... end` (`1` -> `100 + 200`): 0 rebuilds!
      edit1_text = initial_action.sub("    1", "    100 + 200")
      edit1 = vfs.change(uri, 2, [{nil, nil, edit1_text}], PositionEncoding::UTF16)
      idx.update(edit1).should be_false
      idx.rebuilds.should eq 1
      idx.def_map.should be map
      map.stats.failed.should eq 0

      new_body_range = map.lookup_member(show, "action_call_body").first.item.range
      new_body_range.start.should eq old_body_range.start
      new_body_range.end.should eq old_body_range.end + 8_u32
      new_after_range = map[map.lookup_path("After").not_nil!].sites.first.item.range
      new_after_range.start.should eq old_after_range.start + 8_u32
      expr_offset = edit1_text.byte_index("100 + 200").not_nil!.to_u32
      map.namespace_at(state.id, expr_offset).should eq show

      # Changing the route path changes `add_route` arguments -> rebuilds cleanly.
      edit2_text = edit1_text.sub(%("/users"), %("/members"))
      edit2 = vfs.change(uri, 3, [{nil, nil, edit2_text}], PositionEncoding::UTF16)
      idx.update(edit2).should be_true
      rebuilt2 = idx.def_map
      idx.rebuilds.should eq 2
      rebuilt2.lookup_member(rebuilt2.lookup_path("ShowAction").not_nil!, "action_call_body").size.should eq 1
    end
  end

  it "updates outer namespace macros containing unchanged sibling nested calls in place" do
    initial = <<-CR
      macro gen_extra
        def extra; end
      end

      macro make_box(name, &block)
        struct {{name}}
          {{yield}}
        end
      end

      make_box Box do
        def bar
          1
        end
        gen_extra
      end
      CR

    with_temp_project({
      "shard.yml"  => "name: box_app\ntargets:\n  box_app:\n    main: src/app.cr\n",
      "src/app.cr" => initial,
    }) do |root|
      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      idx = Workspace::Index.new(proj, vfs)
      idx.load(workers: 1)

      map = idx.def_map
      idx.rebuilds.should eq 1
      box = map.lookup_path("Box").not_nil!
      map.lookup_member(box, "bar").size.should eq 1
      map.lookup_member(box, "extra").size.should eq 1

      app_path = File.join(root, "src/app.cr")
      uri = VFS.uri_for(app_path)
      state = vfs.open(uri, initial, 1)
      idx.update(state).should be_false

      old_bar = map.lookup_member(box, "bar").first.item.range
      old_gen = map.expansions.for_file(state.id).find!(&.macro_name.== "gen_extra").call_range

      edit1_text = initial.sub("    1", "    12345")
      edit1 = vfs.change(uri, 2, [{nil, nil, edit1_text}], PositionEncoding::UTF16)
      idx.update(edit1).should be_false
      idx.rebuilds.should eq 1

      new_bar = map.lookup_member(box, "bar").first.item.range
      new_bar.start.should eq old_bar.start
      new_bar.end.should eq old_bar.end + 4_u32
      new_gen = map.expansions.for_file(state.id).find!(&.macro_name.== "gen_extra").call_range
      new_gen.start.should eq old_gen.start + 4_u32
      new_gen.end.should eq old_gen.end + 4_u32
    end
  end

  it "keeps def bodies and downstream defs intact across dangling . before end and if" do
    initial = <<-CR
      class UserQuery
        def self.new
          super
        end
      end

      class Sample
        def foo
          if true
            1
          end
        end

        def bar
          2
        end
      end
      CR

    with_temp_project({
      "shard.yml"  => "name: sample\ntargets:\n  sample:\n    main: src/app.cr\n",
      "src/app.cr" => initial,
    }) do |root|
      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      idx = Workspace::Index.new(proj, vfs)
      idx.load(workers: 1)

      map = idx.def_map
      idx.rebuilds.should eq 1
      sample = map.lookup_path("Sample").not_nil!
      old_bar = map.lookup_member(sample, "bar").first.item.range

      app_path = File.join(root, "src/app.cr")
      uri = VFS.uri_for(app_path)
      state = vfs.open(uri, initial, 1)
      idx.update(state).should be_false

      # Before `if true` inside `def foo`.
      dot_before_if = initial.sub("    if true", "    UserQuery.new.\n    if true")
      idx.update(vfs.change(uri, 2, [{nil, nil, dot_before_if}], PositionEncoding::UTF16)).should be_false
      idx.rebuilds.should eq 1
      idx.def_map.should be map
      delta = (dot_before_if.bytesize - initial.bytesize).to_u32
      new_bar = map.lookup_member(sample, "bar").first.item.range
      new_bar.start.should eq old_bar.start + delta
      new_bar.end.should eq old_bar.end + delta

      # Typing the next identifier character stays at 1 rebuild.
      ident_before_if = dot_before_if.sub("    UserQuery.new.", "    UserQuery.new.e")
      idx.update(vfs.change(uri, 3, [{nil, nil, ident_before_if}], PositionEncoding::UTF16)).should be_false
      idx.rebuilds.should eq 1
      new_bar2 = map.lookup_member(sample, "bar").first.item.range
      new_bar2.start.should eq old_bar.start + delta + 1_u32

      # Before `end` at the bottom of `def foo`.
      dot_before_end = initial.sub("    end\n  end", "    end\n    UserQuery.new.\n  end")
      idx.update(vfs.change(uri, 4, [{nil, nil, dot_before_end}], PositionEncoding::UTF16)).should be_false
      idx.rebuilds.should eq 1
      end_delta = (dot_before_end.bytesize - initial.bytesize).to_u32
      bar_at_end = map.lookup_member(sample, "bar").first.item.range
      bar_at_end.start.should eq old_bar.start + end_delta
      bar_at_end.end.should eq old_bar.end + end_delta
    end
  end

  it "avoids rebuilding inside Lucky-style DSL blocks on dangling . and ::" do
    routable = <<-'CR'
      module Routable
        NORMALIZED_ROUTES = {} of Nil => Nil

        macro get(path)
          match(:get, {{ path }}) do
            {{ yield }}
          end
        end

        macro match(method, path)
          add_route({{ method }}, {{ path }})
          setup_call_method({{ yield }})
        end

        macro add_route(method, path)
          enforce_route_uniqueness({{ method }}, {{ path }})
        end

        macro enforce_route_uniqueness(method, path)
          {% key = "#{method.id} #{path.id}" %}
          {% if NORMALIZED_ROUTES[key] %}
            {% raise "duplicate route" %}
          {% else %}
            {% NORMALIZED_ROUTES[key] = true %}
          {% end %}
        end

        macro setup_call_method(body)
          private def call_body
            {{ body }}
          end
        end
      end
      CR
    initial = <<-CR
      require "./routable"

      class ShowAction
        include Routable

        get "/users" do
          if show_more
            1
          end
        end

        private def helper
          2
        end
      end
      CR

    with_temp_project({
      "shard.yml"       => "name: lucky_dangling\ntargets:\n  lucky_dangling:\n    main: src/app.cr\n",
      "src/routable.cr" => routable,
      "src/app.cr"      => initial,
    }) do |root|
      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      idx = Workspace::Index.new(proj, vfs)
      idx.load(workers: 1)

      map = idx.def_map
      idx.rebuilds.should eq 1
      show = map.lookup_path("ShowAction").not_nil!
      map.lookup_member(show, "helper").size.should eq 1
      old_helper = map.lookup_member(show, "helper").first.item.range

      app_path = File.join(root, "src/app.cr")
      uri = VFS.uri_for(app_path)
      state = vfs.open(uri, initial, 1)
      idx.update(state).should be_false

      edits = [
        initial.sub("    if show_more", "    UserQuery.\n    if show_more"),
        initial.sub("    if show_more", "    UserQuery.new.\n    if show_more"),
        initial.sub("    if show_more", "    IO::\n    if show_more"),
      ]

      # Check sequence before `if`: `UserQuery.` -> `UserQuery.new.` -> `UserQuery.new.e`.
      ver = 1
      e1 = edits[0]
      idx.update(vfs.change(uri, (ver += 1).to_i64, [{nil, nil, e1}], PositionEncoding::UTF16)).should be_false
      idx.rebuilds.should eq 1
      idx.def_map.should be map
      map.lookup_member(show, "helper").first.item.range.start.should eq old_helper.start + (e1.bytesize - initial.bytesize).to_u32
      ns_offset1 = e1.byte_index("UserQuery.").not_nil!.to_u32
      map.namespace_at(state.id, ns_offset1).should eq show

      e2 = edits[1]
      idx.update(vfs.change(uri, (ver += 1).to_i64, [{nil, nil, e2}], PositionEncoding::UTF16)).should be_false
      idx.rebuilds.should eq 1
      e3 = e2.sub("UserQuery.new.", "UserQuery.new.e")
      idx.update(vfs.change(uri, (ver += 1).to_i64, [{nil, nil, e3}], PositionEncoding::UTF16)).should be_false
      idx.rebuilds.should eq 1
      ns_offset3 = e3.byte_index("UserQuery.new.e").not_nil!.to_u32
      map.namespace_at(state.id, ns_offset3).should eq show

      # Check `IO::` before `if`.
      e4 = edits[2]
      idx.update(vfs.change(uri, (ver += 1).to_i64, [{nil, nil, e4}], PositionEncoding::UTF16)).should be_false
      idx.rebuilds.should eq 1
      map.lookup_member(show, "helper").first.item.range.start.should eq old_helper.start + (e4.bytesize - initial.bytesize).to_u32

      # Check `UserQuery.new.` right before `end` of `get ... do ... end`.
      e5 = initial.sub("    end\n  end", "    end\n    UserQuery.new.\n  end")
      idx.update(vfs.change(uri, (ver += 1).to_i64, [{nil, nil, e5}], PositionEncoding::UTF16)).should be_false
      idx.rebuilds.should eq 1
      map.lookup_member(show, "helper").first.item.range.start.should eq old_helper.start + (e5.bytesize - initial.bytesize).to_u32
    end
  end

  it "updates plain defs in place across dangling ., but rebuilds for non-def declarations, strings, or macro bodies with trailing ." do
    initial = <<-CR
      class Holder
        S = "a 
      end"

        macro m
          x
        end

        def foo
          1
        end

        def bar
          2
        end
      end
      CR

    with_temp_project({
      "shard.yml"  => "name: neg_dangling\ntargets:\n  neg_dangling:\n    main: src/app.cr\n",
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

      # 1a. Deleting plain `def bar` while adding `UserQuery.new.` before `end` updates in place.
      del_bar = initial.sub("    1", "    UserQuery.new.").sub("\n  def bar\n    2\n  end", "")
      idx.update(vfs.change(uri, 2, [{nil, nil, del_bar}], PositionEncoding::UTF16)).should be_false
      idx.def_map.should be map
      idx.rebuilds.should eq 1
      holder = map.lookup_path("Holder").not_nil!
      map.lookup_member(holder, "bar").should be_empty
      map.lookup_member(holder, "foo").size.should eq 1

      # Restoring `def bar` also updates in place.
      idx.update(vfs.change(uri, 3, [{nil, nil, initial}], PositionEncoding::UTF16)).should be_false
      idx.def_map.should be map
      idx.rebuilds.should eq 1
      map.lookup_member(holder, "bar").size.should eq 1

      # 1b. Deleting a non-def declaration (`macro m`) while adding `UserQuery.new.` before `end` must rebuild.
      del_macro = initial.sub("    1", "    UserQuery.new.").sub("\n  macro m\n    x\n  end", "")
      idx.update(vfs.change(uri, 4, [{nil, nil, del_macro}], PositionEncoding::UTF16)).should be_true
      idx.def_map
      idx.rebuilds.should eq 2

      # Restore and settle before next guard.
      idx.update(vfs.change(uri, 5, [{nil, nil, initial}], PositionEncoding::UTF16)).should be_true
      idx.def_map
      idx.rebuilds.should eq 3

      # 2. Editing `S = "a \nend"` -> `S = "a.\nend"` inside a string literal must rebuild.
      str_dot = initial.sub(%(S = "a ), %(S = "a.))
      idx.update(vfs.change(uri, 6, [{nil, nil, str_dot}], PositionEncoding::UTF16)).should be_true
      rebuilt_str = idx.def_map
      idx.rebuilds.should eq 4
      holder = rebuilt_str.lookup_path("Holder").not_nil!
      rebuilt_str.lookup_member(holder, "S").first.item.detail.not_nil!.should contain("a.")

      # 3. Editing a `macro` body to end a line in `.` before `end` must rebuild.
      macro_dot = str_dot.sub("    x\n", "    x.\n")
      idx.update(vfs.change(uri, 7, [{nil, nil, macro_dot}], PositionEncoding::UTF16)).should be_true
      idx.def_map
      idx.rebuilds.should eq 5
    end
  end

  describe "explicit-receiver def placement" do
    it "places macro-expanded top-level def Foo.bar on Foo without polluting PROGRAM or call-site namespace" do
      src = <<-CR
        module LuckyEnv
          macro add_env(name)
            def LuckyEnv.{{ name.id }}? : Bool
              true
            end
          end

          add_env :development
        end

        LuckyEnv.add_env :foobaz
        CR

      map, _, path_to_id, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      file = path_to_id["/proj/main.cr"]
      lucky_env = map.lookup_path("LuckyEnv").not_nil!

      map[lucky_env].members["self.development?"]?.try(&.size).should eq 1
      foobaz_sites = map[lucky_env].members["self.foobaz?"]? || ([] of Site)
      foobaz_sites.size.should eq 1
      prog(map, "self.foobaz?").should be_empty

      site = foobaz_sites.first
      map.owner_of(site).should eq lucky_env
      map.member_owner_of(site).should eq lucky_env

      # Macro call site at top level must remain in PROGRAM.
      map.namespace_at(file, src.index!("LuckyEnv.add_env :foobaz").to_u32).should eq DefMap::PROGRAM
      map.namespace_at(file, src.index!(":foobaz").to_u32).should eq DefMap::PROGRAM
    end

    it "stops macro lookup at a top-level def Target.foo" do
      src = <<-CR
        class Parent
          macro gen
            def from_parent; 1; end
          end
        end

        class Target < Parent
        end

        def Target.gen
          2
        end

        class Target
          gen
        end
        CR

      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
      target = map.lookup_path("Target").not_nil!
      map[target].members["self.gen"]?.try(&.size).should eq 1
      map[target].members["from_parent"]?.should be_nil
    end

    it "keeps owner_of and namespace_at accurate after in-place position moves" do
      initial = <<-CR
        module Target
          C = 1
        end

        def Target.helper : Int32
          C
        end
        CR

      with_temp_project({
        "shard.yml"  => "name: explicit_move\ntargets:\n  explicit_move:\n    main: src/app.cr\n",
        "src/app.cr" => initial,
      }) do |root|
        vfs = VFS.new
        proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
        idx = Workspace::Index.new(proj, vfs)
        idx.load(workers: 1)

        map = idx.def_map
        rebuilds_before = idx.rebuilds
        app_path = File.join(root, "src/app.cr")
        app_id = vfs.id_for(VFS.uri_for(app_path))
        uri = VFS.uri_for(app_path)
        state = vfs.open(uri, initial, 1)
        idx.update(state).should be_false

        edited = initial.sub("  C\n", "  # padding\n  C\n")
        idx.update(vfs.change(uri, 2, [{nil, nil, edited}], PositionEncoding::UTF16)).should be_false
        idx.rebuilds.should eq rebuilds_before

        target = map.lookup_path("Target").not_nil!
        site = map[target].members["self.helper"].first
        map.owner_of(site).should eq target
        map.namespace_at(app_id, edited.index!("helper : Int32").to_u32).should eq target
        map.namespace_at(app_id, edited.index!("C\nend").to_u32).should eq target
        map.namespace_at(app_id, edited.index!("Target.helper").to_u32).should eq DefMap::PROGRAM
      end
    end
  end

  describe "in-place plain def edits" do
    it "updates plain defs in place across add, rename, signature/visibility/doc edit, def self., and removal" do
      other_src = <<-CR
        class Box
          def over(x : Bool)
            3
          end
        end
        CR
      main_src = <<-CR
        require "./other"

        macro make_prop
          def prop : Int32
            1
          end
        end

        class Box
          def greet(x : Int32) : Int32
            1
          end

          make_prop

          def over(x : Int32)
            1
          end

          def over(x : String)
            2
          end

          def self.build
            Box.new
          end
        end
        CR

      map, builder, path_to_id, id_to_tree = build_in_memory(
        {"/proj/other.cr" => other_src, "/proj/main.cr" => main_src},
        ["/proj/main.cr"],
      )
      file = path_to_id["/proj/main.cr"]
      old_tree = id_to_tree[file]
      parser = Syntax::Parser.new

      box_id = map.lookup_path("Box").not_nil!
      greet_item = mem(map, "Box", "greet").first.item
      over_sites = mem(map, "Box", "over")
      over_bool = over_sites.find! { |s| s.item.signature.not_nil!.params.first.restriction == "Bool" }.item
      old_prop_range = map.expansions.for_file(file).find!(&.macro_name.== "make_prop").call_range

      # 1. Add plain `def added` above `make_prop` and insert an overload in middle of `over`.
      add_text = main_src
        .sub("  def greet(x : Int32) : Int32\n    1\n  end", "  def greet(x : Int32) : Int32\n    1\n  end\n\n  def added : Bool\n    true\n  end")
        .sub("  def over(x : String)", "  def over(x : Float64)\n    4\n  end\n\n  def over(x : String)")
      add_tree = Items::Lower.lower(parser.parse(add_text))
      dc1 = DefMapBuilder::DefChanges.new
      builder.try_update_in_place(map, file, old_tree, add_tree, add_text, def_changes: dc1).should be_true

      mem(map, "Box", "greet").first.item.same?(greet_item).should be_true
      mem(map, "Box", "added").size.should eq 1
      dc1.removed_items.should be_empty
      dc1.changed_names.should eq Set{"added", "over"}

      # Verify same-file overload ordering (important for Docs :ditto:).
      same_file_over = mem(map, "Box", "over").select { |s| s.file == file }
      same_file_over.map { |s| s.item.signature.not_nil!.params.first.restriction }.should eq ["Int32", "Float64", "String"]
      mem(map, "Box", "over").any?(&.item.same?(over_bool)).should be_true

      # Expansion below added def shifted cleanly.
      new_prop_range = map.expansions.for_file(file).find!(&.macro_name.== "make_prop").call_range
      shift = "\n\n  def added : Bool\n    true\n  end".bytesize.to_u32
      new_prop_range.start.should eq old_prop_range.start + shift

      # 2. Edit doc/visibility/signature of `greet` and rename `added` -> `renamed`.
      old_added_id = mem(map, "Box", "added").first.item.object_id
      old_greet_id = greet_item.object_id
      edit_text = add_text
        .sub("  def greet(x : Int32) : Int32\n    1\n  end", "  # updated doc\n  private def greet(x : Int32, y : String) : String\n    y\n  end")
        .sub("def added : Bool", "def renamed : Bool")
      edit_tree = Items::Lower.lower(parser.parse(edit_text))
      dc2 = DefMapBuilder::DefChanges.new
      builder.try_update_in_place(map, file, old_tree, edit_tree, edit_text, def_changes: dc2).should be_true

      dc2.removed_items.to_set.should eq Set{old_greet_id, old_added_id}
      dc2.changed_names.should eq Set{"greet", "added", "renamed"}
      mem(map, "Box", "added").should be_empty
      mem(map, "Box", "renamed").size.should eq 1
      new_greet = mem(map, "Box", "greet").first.item
      new_greet.visibility.should eq Items::Visibility::Private
      new_greet.doc.should eq "updated doc"
      new_greet.signature.not_nil!.return_type.should eq "String"

      # 3. Add `def self.extra`, then remove it alongside `over(Float64)`.
      self_add_text = edit_text.sub("  def self.build\n    Box.new\n  end", "  def self.build\n    Box.new\n  end\n\n  def self.extra\n    1\n  end")
      dc3 = DefMapBuilder::DefChanges.new
      builder.try_update_in_place(map, file, old_tree, Items::Lower.lower(parser.parse(self_add_text)), self_add_text, def_changes: dc3).should be_true
      mem(map, "Box", "self.extra").size.should eq 1
      dc3.changed_names.should eq Set{"extra"}

      extra_id = mem(map, "Box", "self.extra").first.item.object_id
      over_f64_id = mem(map, "Box", "over").find! { |s| s.item.signature.not_nil!.params.first.restriction == "Float64" }.item.object_id
      rem_text = self_add_text
        .sub("\n  def self.extra\n    1\n  end", "")
        .sub("\n  def over(x : Float64)\n    4\n  end\n", "")
      dc4 = DefMapBuilder::DefChanges.new
      builder.try_update_in_place(map, file, old_tree, Items::Lower.lower(parser.parse(rem_text)), rem_text, def_changes: dc4).should be_true
      mem(map, "Box", "self.extra").should be_empty
      mem(map, "Box", "over").select { |s| s.file == file }.size.should eq 2
      dc4.removed_items.to_set.should eq Set{extra_id, over_f64_id}
      dc4.changed_names.should eq Set{"extra", "over"}
      map[box_id].members["prop"].size.should eq 1
    end

    it "fails closed without mutating DefMap when any in-place def guard rejects" do
      parser = Syntax::Parser.new

      # Helper to run a negative guard check and verify no DefMap/old_tree mutation.
      assert_rejected = ->(label : String, initial : String, edited : String, target_ns : String, expected_absent : String) do
        map, builder, path_to_id, id_to_tree = build_in_memory({"/proj/main.cr" => initial}, ["/proj/main.cr"])
        file = path_to_id["/proj/main.cr"]
        old_tree = id_to_tree[file]
        new_tree = Items::Lower.lower(parser.parse(edited))
        dc = DefMapBuilder::DefChanges.new
        {label, builder.try_update_in_place(map, file, old_tree, new_tree, edited, def_changes: dc)}.should eq({label, false})
        {label, dc.empty?}.should eq({label, true})
        mem(map, target_ns, expected_absent).should be_empty
      end

      # Guard 1a: `macro method_added` on the class itself.
      src_hook = <<-CR
        class Guarded
          macro method_added(m)
          end
          def base; 1; end
        end
        CR
      assert_rejected.call("method_added self", src_hook, src_hook.sub("def base; 1; end", "def base; 1; end\n  def added; 2; end"), "Guarded", "added")

      # Guard 1b: `macro method_added` inherited from an included module.
      src_mod_hook = <<-CR
        module Hooked
          macro method_added(m)
          end
        end
        class Child
          include Hooked
          def base; 1; end
        end
        CR
      assert_rejected.call("method_added module", src_mod_hook, src_mod_hook.sub("def base; 1; end", "def base; 1; end\n  def added; 2; end"), "Child", "added")

      # Guard 2: def inside `suppressed_inline` range.
      src_inline = <<-CR
        class Box
          def plain; 1; end
        end
        CR
      map_s, builder_s, p_s, t_s = build_in_memory({"/proj/main.cr" => src_inline}, ["/proj/main.cr"])
      f_s = p_s["/proj/main.cr"]
      plain_range = mem(map_s, "Box", "plain").first.item.range
      map_s.expansions.record_suppressed_inline(f_s, plain_range)
      rem_inline = "class Box\nend\n"
      builder_s.try_update_in_place(map_s, f_s, t_s[f_s], Items::Lower.lower(parser.parse(rem_inline)), rem_inline).should be_false
      mem(map_s, "Box", "plain").size.should eq 1

      # Guard 3a: TypeMetaRead (`@type.methods`) on the edited namespace.
      src_methods = <<-CR
        class MetaSelf
          def base; 1; end
          macro finished
            {% for m in @type.methods %}
            {% end %}
          end
        end
        CR
      assert_rejected.call("@type.methods", src_methods, src_methods.sub("def base; 1; end", "def base; 1; end\n  def added; 2; end"), "MetaSelf", "added")

      # Guard 3b: TypeMetaRead (`all_methods` / `has_method?`) on a subclass when editing parent.
      ["all_methods", "has_method?(:foo)"].each do |query|
        src_sub = <<-CR
          class Parent
            def base; 1; end
          end
          class Child < Parent
            macro finished
              {% _x = @type.#{query} %}
            end
          end
          CR
        assert_rejected.call("@type.#{query}", src_sub, src_sub.sub("def base; 1; end", "def base; 1; end\n  def added; 2; end"), "Parent", "added")
      end

      # Reflected def body mutation (Guard in prepare_non_macro_or_def_update + hash check).
      src_reflected = <<-CR
        class Host
          macro finished
            {% for m in @type.methods %}
              {% if m.body.stringify.includes?("ONE") %}
                def saw_one; end
              {% end %}
            {% end %}
          end
          def alpha
            ONE
          end
        end
        CR
      map_r, builder_r, p_r, t_r = build_in_memory({"/proj/main.cr" => src_reflected}, ["/proj/main.cr"])
      f_r = p_r["/proj/main.cr"]
      map_r.reflected_def_bodies[f_r]?.should_not be_nil
      edit_body = src_reflected.sub("ONE\n  end", "TWO\n  end")
      builder_r.try_update_in_place(map_r, f_r, t_r[f_r], Items::Lower.lower(parser.parse(edit_body)), edit_body).should be_false
      mem(map_r, "Host", "saw_one").size.should eq 1

      # Guard 4: `def self.gen` added/removed when macro/expansion named `gen` exists.
      src_macro_gen = <<-CR
        class Parent
          macro gen
            def generated_by_macro; end
          end
        end
        class Target < Parent
          gen
        end
        CR
      assert_rejected.call("def self.gen added", src_macro_gen, src_macro_gen.sub("  gen\n", "  def self.gen; end\n  gen\n"), "Target", "self.gen")

      src_macro_gen_rem = <<-CR
        class Parent
          macro gen
            def generated_by_macro; end
          end
        end
        class Target < Parent
          def self.gen; end
        end
        CR
      map_g, builder_g, p_g, t_g = build_in_memory({"/proj/main.cr" => src_macro_gen_rem}, ["/proj/main.cr"])
      f_g = p_g["/proj/main.cr"]
      rem_self_gen = src_macro_gen_rem.sub("  def self.gen; end\n", "")
      builder_g.try_update_in_place(map_g, f_g, t_g[f_g], Items::Lower.lower(parser.parse(rem_self_gen)), rem_self_gen).should be_false
      mem(map_g, "Target", "self.gen").size.should eq 1

      # Guard 5 / structural non-plain items: adding `@x = 1` (`Origin::Assigned`) or non-def declarations.
      src_plain = <<-CR
        class Plain
          def a
            1
          end
        end
        CR
      [
        src_plain.sub("1\n", "@x = 1\n"),
        src_plain + "\nclass AddedClass; end\n",
        src_plain + "\nmodule AddedMod; end\n",
        src_plain + "\nmacro added_mac; end\n",
        src_plain.sub("end\n", "  CONST = 1\nend\n"),
        src_plain.sub("class Plain\n", "module Mix; end\nclass Plain\n").sub("def a", "include Mix\n  def a"),
      ].each do |non_plain|
        map_p, builder_p, p_p, t_p = build_in_memory({"/proj/main.cr" => src_plain}, ["/proj/main.cr"])
        f_p = p_p["/proj/main.cr"]
        builder_p.try_update_in_place(map_p, f_p, t_p[f_p], Items::Lower.lower(parser.parse(non_plain)), non_plain).should be_false
      end
    end
  end
end

describe "DefMapBuilder lib-body macro expansions" do
  it "parses and indexes fun, type, struct, and global declarations emitted inside a lib" do
    src = <<-CR
      lib LibDemo
        {% for name in ["foo", "bar"] %}
          fun {{ name.id }}(x : Int32) : Int32
          type {{ name.capitalize.id }}Handle = Void*
          struct {{ name.capitalize.id }}Info
            code : Int32
          end
          ${{ name.id }}_errno : Int32
        {% end %}
      end
      CR
    cache = ExpansionCache.new
    2.times do
      map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], cache: cache)
      map.stats.failed.should eq 0
      foo = mem(map, "LibDemo", "foo")
      foo.size.should eq 1
      foo.first.item.kind.should eq Items::ItemKind::Fun
      # ExpansionStore#node_at resolves wrapped lib nodes by their 0-based raw range.
      exp_ref = foo.first.item.expansion.not_nil!
      node = map.expansions.node_at(exp_ref[0], exp_ref[1])
      node.should_not be_nil
      node.not_nil!.kind.should eq Syntax::Kind::FunDef

      mem(map, "LibDemo", "bar").size.should eq 1
      mem(map, "LibDemo", "foo_errno").size.should eq 1

      handle_id = map.lookup_path("LibDemo::FooHandle")
      handle_id.should_not be_nil
      map[handle_id.not_nil!].kind.should eq Semantics::TypeKind::TypeDef

      info_id = map.lookup_path("LibDemo::FooInfo")
      info_id.should_not be_nil
      map[info_id.not_nil!].kind.should eq Semantics::TypeKind::CStruct
    end
  end
end

describe "DefMapBuilder failure telemetry callback" do
  it "reports phase, reason, macro file, and 1-based call line matching BuildStats#failed" do
    src = <<-CR
      macro fail_eval
        {{ env("SECRET") }}
      end

      macro fail_syntax
        {{ "def (broken".id }}
      end

      class Base
        macro inherited
          {{ run("./gen") }}
        end
      end

      class Sub < Base
      end

      fail_eval
      fail_syntax
      {% puts env("OTHER") %}
      CR
    parser = Syntax::Parser.new
    fid = FileId.new(1_u32)
    tree = Items::Lower.lower(parser.parse(src))
    failures = [] of Semantics::ExpansionFailure
    builder = DefMapBuilder.new(
      Set(String).new,
      ->(id : FileId) { id == fid ? tree : nil },
      ->(id : FileId) { id == fid ? "/proj/main.cr" : nil },
      ->(id : FileId) { id == fid ? src : nil },
      ->(_r : String, _f : String) { [] of FileId },
      on_failure: ->(f : Semantics::ExpansionFailure) { failures << f },
    )
    map = builder.build([fid])
    map.stats.failed.should eq failures.size
    failures.size.should eq 4

    by_phase = failures.group_by(&.phase)
    by_phase["hook_eval"].size.should eq 1
    by_phase["hook_eval"].first.reason.should contain("unsupported top-level macro method run")
    by_phase["call_eval"].size.should eq 1
    by_phase["call_eval"].first.macro_name.should eq "fail_eval"
    by_phase["call_eval"].first.call_file.should eq "/proj/main.cr"
    by_phase["call_eval"].first.call_line.should eq 18
    by_phase["call_invalid_syntax"].size.should eq 1
    by_phase["call_invalid_syntax"].first.snippet.not_nil!.should contain("def (broken")
    by_phase["inline_eval"].size.should eq 1
    by_phase["inline_eval"].first.call_line.should eq 20
  end
end

describe "DefMapBuilder stdout capture" do
  it "captures puts output across inline macros, macro calls, and hooks when stdout_io is set" do
    src = <<-CR
      macro greet(who)
        {% puts "call:" + who.stringify %}
      end

      module M
        macro included
          {% puts "inc:" + @type.name.stringify %}
        end
      end

      class C
        include M
        greet("world")
        {% puts "inline:ok" %}
      end

      macro finished
        {% puts "fin:done" %}
      end
      CR
    buf = IO::Memory.new
    cache = ExpansionCache.new
    build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], cache: cache, stdout_io: buf)
    buf.to_s.lines.should eq ["inc:C", "call:\"world\"", "inline:ok", "fin:done"]

    # Second build with a warm cache still captures stdout rather than skipping it.
    buf2 = IO::Memory.new
    build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"], cache: cache, stdout_io: buf2)
    buf2.to_s.lines.should eq ["inc:C", "call:\"world\"", "inline:ok", "fin:done"]
  end
end

describe "DefMapBuilder generic hook type parameters" do
  it "resolves instantiated module and superclass type params (including T::Nested and T::CONST) and invalidates cache on change" do
    base_defs = <<-CR
      class Int64; end
      class Bool; end
      class Float64; end
      class User
        alias PK = Int64
        TABLE = "users"
        class Meta; end
        def valid?; true; end
      end
      class Post
        alias PK = Int64
        TABLE = "posts"
        class Meta; end
      end
      module Queryable(T)
        macro included
          def self.find(id : {{ T::PK }}) : {{ T }}
            raise ""
          end
          def table_name
            {{ T::TABLE }}
          end
          {% if T.has_method?(:valid?) %}
            def checked_first : {{ T }}
              raise ""
            end
          {% end %}
        end
      end
      module Outer(X)
      end
      module Inner(Y)
        include Outer(Y)
        macro included
          def trans_val : {{ X }}
            raise ""
          end
        end
      end
      class GenBase(T)
        macro inherited
          def base_val : {{ T }}
            raise ""
          end
        end
      end
      CR

    src1 = "#{base_defs}\n" + <<-CR
      class UserQuery
        include Queryable(User)
      end
      class TransUser
        include Inner(Bool)
      end
      class Sub < GenBase(Float64)
      end
      CR

    cache = ExpansionCache.new
    map1, _, _, _ = build_in_memory({"/proj/main.cr" => src1}, ["/proj/main.cr"], cache: cache)
    map1.stats.failed.should eq 0
    uq1 = map1.lookup_path("UserQuery").not_nil!
    map1.lookup_member(uq1, "self.find").size.should eq 1
    map1.lookup_member(uq1, "table_name").size.should eq 1
    map1.lookup_member(uq1, "checked_first").size.should eq 1

    tu = map1.lookup_path("TransUser").not_nil!
    map1.lookup_member(tu, "trans_val").size.should eq 1
    sub = map1.lookup_path("Sub").not_nil!
    map1.lookup_member(sub, "base_val").size.should eq 1

    # Changing `include Queryable(User)` to `include Queryable(Post)` must invalidate
    # the cached `included` hook expansion via PathRead on `T`.
    src2 = "#{base_defs}\n" + <<-CR
      class UserQuery
        include Queryable(Post)
      end
      class TransUser
        include Inner(Bool)
      end
      class Sub < GenBase(Float64)
      end
      CR
    map2, _, _, _ = build_in_memory({"/proj/main.cr" => src2}, ["/proj/main.cr"], cache: cache)
    map2.stats.failed.should eq 0
    uq2 = map2.lookup_path("UserQuery").not_nil!
    map2.lookup_member(uq2, "self.find").size.should eq 1
    map2.lookup_member(uq2, "checked_first").should be_empty
  end

  it "lazily recovers static fallback items when a dynamic inline macro inside an expansion fails" do
    # `env(...)` fails closed in the macro interpreter, so the expanded `{% if %}`
    # fails dynamically and must still recover its static fallback defs lazily.
    src = <<-CR
      macro emit_guarded
        \\{% if env("MISSING_FLAG") == "1" %}
          def fallback_branch_a : Int32
            1
          end
        \\{% else %}
          def fallback_branch_b : String
            "b"
          end
        \\{% end %}
      end

      class Guarded
        emit_guarded
      end
      CR
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    g = map.lookup_path("Guarded").not_nil!
    map.lookup_member(g, "fallback_branch_a").size.should eq 1
    map.lookup_member(g, "fallback_branch_b").size.should eq 1
  end

  it "disposes transient expansion trees while pinning trees referenced by committed constant NodeVs" do
    # 20 plain expansions (no macros defined) + 1 macro committing a Call NodeV
    # into a constant array that a later `finished` hook reads.
    calls = (0...20).map { |i| "gen_def m#{i}" }.join("\n  ")
    src = <<-CR
      macro gen_def(name)
        def {{name}} : Int32
          1
        end
      end

      class Host
        SAVED = [] of Nil

        macro capture(expr)
          {% SAVED << expr %}
        end

        #{calls}
        capture foo(1, 2)

        macro finished
          {% for e in SAVED %}
            def captured_{{e.name.id}} : Int32
              {{e.args.size}}
            end
          {% end %}
        end
      end
      CR
    # Prime any shared caches first.
    build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])

    before = Syntax::Tree.live_count
    map, _, _, _ = build_in_memory({"/proj/main.cr" => src}, ["/proj/main.cr"])
    after = Syntax::Tree.live_count

    host = map.lookup_path("Host").not_nil!
    map.lookup_member(host, "m0").size.should eq 1
    map.lookup_member(host, "m19").size.should eq 1
    # Committed `NodeV` stayed valid through `finished`.
    map.lookup_member(host, "captured_foo").size.should eq 1
    # Only the file parse (1), pinned NodeV tree (<= 1), and cached expansion trees stay live.
    (after - before).should be <= map.expansions.cached_tree_count + 4
  end
end
