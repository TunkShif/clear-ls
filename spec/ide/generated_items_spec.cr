require "../spec_helper"
require "file_utils"

include ClearLS

private def with_temp_project(files : Hash(String, String), &)
  root = File.tempname("clear-ls-exp-ide")
  files.each do |rel, text|
    full = File.join(root, rel)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, text)
  end
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

private def range_of(src : String, needle : String) : TextRange
  start = src.byte_index(needle).not_nil!.to_u32
  TextRange.new(start, start + needle.bytesize.to_u32)
end

private def assert_valid_symbol_ranges(syms : Array(IDE::SymbolInfo)) : Nil
  syms.each do |s|
    s.range.covers?(s.selection_range).should be_true, "expected #{s.name} range #{s.range} to cover selection_range #{s.selection_range}"
    assert_valid_symbol_ranges(s.children)
  end
end

private def dummy_macro_site(file : FileId, name : String) : Semantics::Site
  item = Items::Item.new(Items::ItemKind::Macro, name, TextRange.new(0_u32, 1_u32), TextRange.new(0_u32, 1_u32))
  Semantics::Site.new(file, item)
end

describe "IDE integration with ExpansionStore" do
  it "loads synthesized and exact-source def_node, infers return types, and attributes generator accurately" do
    src = <<-CR
      class Object; end
      class Reference < Object; end
      class Value < Object; end
      struct Number < Value; end
      struct Int < Number; end
      struct Int32 < Int; end
      class String < Reference; end

      class BaseNode
        # Base helper doc.
        def user_fn
          "base"
        end
      end

      node MyNode do
        # :inherit:
        def user_fn
          "hi"
        end
      end

      class Foo
        getter title : String = "t"
        DSL.define
      end

      def check(n : MyNode, f : Foo)
        a = f.answer
        b = n.user_fn
      end
      CR

    vfs = VFS.new
    uri = VFS.uri_for("/tmp/exp_typing_test.cr")
    state = vfs.open(uri, src, 1_i64)
    file = state.id

    map = Semantics::DefMap.new
    map.add_file(file, Items::Lower.lower(state.tree))

    # 1. Register `node MyNode do ... end` expansion with exact-source `def user_fn`.
    node_call_range = range_of(src, "node MyNode do\n  # :inherit:\n  def user_fn\n    \"hi\"\n  end\nend")
    my_node_name_range = range_of(src, "MyNode")
    user_fn_range = range_of(src, "def user_fn\n    \"hi\"\n  end")
    user_fn_name_range = TextRange.new(user_fn_range.start + 4_u32, user_fn_range.start + 11_u32)

    my_node_item = Items::Item.new(
      Items::ItemKind::Class,
      "MyNode",
      node_call_range,
      my_node_name_range,
      origin: Items::Origin::Macro,
      header: Items::TypeHeader.new(["MyNode"], false, [] of String, nil, "BaseNode", false, nil),
    )
    user_fn_item = Items::Item.new(
      Items::ItemKind::Def,
      "user_fn",
      user_fn_range,
      user_fn_name_range,
      origin: Items::Origin::Macro,
      doc: ":inherit:",
      signature: Items::Signature.new([] of Items::Param, nil, [] of String, nil, false, false, nil),
    )
    user_fn_item.exact_source = true
    my_node_item.children << user_fn_item

    my_node_id = map.declare_namespace(file, my_node_item)
    map.add_member(my_node_id, file, user_fn_item)

    node_exp = map.expansions.add(
      file,
      node_call_range,
      "node",
      dummy_macro_site(file, "node"),
      "class MyNode < BaseNode\n  def user_fn\n    \"hi\"\n  end\nend",
      Macros::SpanMap.new(file, node_call_range),
      root_items: [my_node_item],
      mapped_namespaces: [{file, user_fn_range, my_node_id}],
    )
    my_node_item.expansion = {node_exp.id, TextRange.new(0_u32, node_exp.text.bytesize.to_u32)}
    map.invalidate_caches

    # 2. Register receiver-qualified `DSL.define` inside `class Foo` with a synthesized def.
    foo_id = map.lookup_path("Foo").not_nil!
    dsl_call_range = range_of(src, "DSL.define")
    dsl_text = "def answer\n  42\nend"
    dsl_raw_range = TextRange.new(0_u32, dsl_text.bytesize.to_u32)

    answer_item = Items::Item.new(
      Items::ItemKind::Def,
      "answer",
      dsl_call_range,
      dsl_call_range,
      origin: Items::Origin::Macro,
      signature: Items::Signature.new([] of Items::Param, nil, [] of String, nil, false, false, nil),
    )
    dsl_exp = map.expansions.add(
      file,
      dsl_call_range,
      "DSL.define",
      dummy_macro_site(file, "define"),
      dsl_text,
      Macros::SpanMap.new(file, dsl_call_range),
      root_items: [answer_item],
    )
    answer_item.expansion = {dsl_exp.id, dsl_raw_range}
    map.add_member(foo_id, file, answer_item)

    typing = IDE::Typing.new(map, vfs)

    # Synthesized def_node loads directly from ExpansionStore.
    answer_site = map[foo_id].members["answer"].first
    synth_node = typing.def_node(answer_site).not_nil!
    synth_node.kind.method_def?.should be_true
    synth_node.text.should eq dsl_text

    # Exact-source def_node loads from the real file's CST.
    user_fn_site = map[my_node_id].members["user_fn"].first
    exact_node = typing.def_node(user_fn_site).not_nil!
    exact_node.kind.method_def?.should be_true
    exact_node.range.should eq user_fn_range
    exact_node.text.should eq "def user_fn\n    \"hi\"\n  end"

    # Typing#generator returns expansion macro_name for synthesized items,
    # nil for exact-source yielded defs, and keeps CST walk for built-in accessors.
    typing.generator(answer_site).should eq "DSL.define"
    typing.generator(Semantics::Site.new(file, my_node_item)).should eq "node"
    typing.generator(user_fn_site).should be_nil
    title_site = map[foo_id].members["title"].first
    typing.generator(title_site).should eq "getter"

    # End-to-end return type inference through Typing / Types::Infer summary.
    bodies = IDE::Bodies.new(state)
    check_offset = src.byte_index("a = f.answer").not_nil!.to_u32
    body, inf = typing.infer_at(state, bodies, check_offset).not_nil!

    a_binding = body.bindings.find! { |b| b.name == "a" }
    b_binding = body.bindings.find! { |b| b.name == "b" }
    typing.table.to_s(inf.binding_type(a_binding.id)).should eq "Int32"
    typing.table.to_s(inf.binding_type(b_binding.id)).should eq "String"

    # Docs.for resolves `:inherit:` on an exact-source def inside `{{ yield }}`
    # via `DefMap#namespace_at` -> `MyNode` -> `BaseNode`.
    IDE::Docs.for(map, user_fn_site).should eq "Base helper doc."
  end

  it "includes macro-generated types and methods in document_symbols and workspace_symbols" do
    src = <<-CR
      class Before
      end

      node MyNode do
        def user_fn
          1
        end
      end

      class Foo
        def first
          1
        end

        DSL.define

        def last
          2
        end
      end

      class After
      end
      CR

    with_temp_project({"shard.yml" => "name: app", "src/app.cr" => src}) do |root|
      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      index = Workspace::Index.new(proj, vfs)
      index.load

      app_path = File.join(root, "src/app.cr")
      state = vfs.open(VFS.uri_for(app_path), src, 1_i64)
      file = state.id
      map = index.def_map

      # 1. Top-level expansion (`node MyNode do def user_fn; end; end`)
      node_call_range = range_of(src, "node MyNode do\n  def user_fn\n    1\n  end\nend")
      my_node_name_range = range_of(src, "MyNode")
      user_fn_range = range_of(src, "def user_fn\n    1\n  end")
      user_fn_name_range = TextRange.new(user_fn_range.start + 4_u32, user_fn_range.start + 11_u32)

      my_node_item = Items::Item.new(
        Items::ItemKind::Class,
        "MyNode",
        node_call_range,
        my_node_name_range,
        origin: Items::Origin::Macro,
        header: Items::TypeHeader.new(["MyNode"], false, [] of String, nil, nil, false, nil),
      )
      user_fn_item = Items::Item.new(
        Items::ItemKind::Def,
        "user_fn",
        user_fn_range,
        user_fn_name_range,
        origin: Items::Origin::Macro,
        signature: Items::Signature.new([] of Items::Param, nil, [] of String, nil, false, false, nil),
      )
      user_fn_item.exact_source = true
      my_node_item.children << user_fn_item

      my_node_id = map.declare_namespace(file, my_node_item)
      map.add_member(my_node_id, file, user_fn_item)
      exp1 = map.expansions.add(
        file,
        node_call_range,
        "node",
        dummy_macro_site(file, "node"),
        "class MyNode\n  def user_fn\n    1\n  end\nend",
        Macros::SpanMap.new(file, node_call_range),
        root_items: [my_node_item],
        mapped_namespaces: [{file, user_fn_range, my_node_id}],
      )
      my_node_item.expansion = {exp1.id, TextRange.new(0_u32, exp1.text.bytesize.to_u32)}

      # 2. Nested expansion inside `class Foo` (`DSL.define`), including an item
      #    whose initial `range` does not cover `name_range` to verify LSP invariant clamping.
      foo_id = map.lookup_path("Foo").not_nil!
      dsl_call_range = range_of(src, "DSL.define")
      out_of_bounds_sel = TextRange.new(dsl_call_range.start, dsl_call_range.end + 2_u32)
      answer_item = Items::Item.new(
        Items::ItemKind::Def,
        "answer",
        dsl_call_range,
        out_of_bounds_sel,
        origin: Items::Origin::Macro,
        signature: Items::Signature.new([] of Items::Param, nil, [] of String, nil, false, false, nil),
      )
      inner_item = Items::Item.new(
        Items::ItemKind::Class,
        "Inner",
        dsl_call_range,
        dsl_call_range,
        origin: Items::Origin::Macro,
        header: Items::TypeHeader.new(["Inner"], false, [] of String, nil, nil, false, nil),
      )
      exp2 = map.expansions.add(
        file,
        dsl_call_range,
        "DSL.define",
        dummy_macro_site(file, "define"),
        "def answer; 42; end\nclass Inner; end",
        Macros::SpanMap.new(file, dsl_call_range),
        root_items: [answer_item, inner_item],
        owner_ns: foo_id,
      )
      answer_item.expansion = {exp2.id, TextRange.new(0_u32, 19_u32)}
      inner_item.expansion = {exp2.id, TextRange.new(20_u32, 36_u32)}
      map.add_member(foo_id, file, answer_item)
      map.declare_namespace(file, inner_item, foo_id)
      map.invalidate_caches

      # Document symbols: top-level and nested in source order, with valid ranges.
      analysis = IDE::Analysis.new(state, index, map)
      syms = analysis.document_symbols
      syms.map(&.name).should eq ["Before", "MyNode", "Foo", "After"]

      my_node_sym = syms[1]
      my_node_sym.children.map(&.name).should eq ["user_fn"]

      foo_sym = syms[2]
      foo_sym.children.map(&.name).should eq ["first", "answer", "Inner", "last"]

      assert_valid_symbol_ranges(syms)

      # Workspace symbols: finds top-level and nested macro-generated symbols with accurate containers.
      ws_node = IDE::Analysis.workspace_symbols([index], "MyNode")
      ws_node.map { |s| {s.name, s.container, s.kind} }.should eq [{"MyNode", nil, Items::ItemKind::Class}]

      ws_user_fn = IDE::Analysis.workspace_symbols([index], "user_fn")
      ws_user_fn.map { |s| {s.name, s.container, s.kind} }.should eq [{"user_fn", "MyNode", Items::ItemKind::Def}]

      ws_answer = IDE::Analysis.workspace_symbols([index], "answer")
      ws_answer.map { |s| {s.name, s.container, s.kind} }.should eq [{"answer", "Foo", Items::ItemKind::Def}]

      ws_inner = IDE::Analysis.workspace_symbols([index], "Inner")
      ws_inner.map { |s| {s.name, s.container, s.kind} }.should eq [{"Inner", "Foo", Items::ItemKind::Class}]
    end
  end

  it "does not misclassify exact-source or expanded macro defs as accessor targets in references" do
    src = <<-CR
      node MyNode do
        def user_fn
          1
        end
      end

      class Foo
        DSL.define
      end

      MyNode.new.user_fn
      Foo.new.alpha
      CR

    with_temp_project({"shard.yml" => "name: app", "src/app.cr" => src}) do |root|
      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      index = Workspace::Index.new(proj, vfs)
      index.load

      app_path = File.join(root, "src/app.cr")
      state = vfs.open(VFS.uri_for(app_path), src, 1_i64)
      file = state.id
      map = index.def_map

      node_call_range = range_of(src, "node MyNode do\n  def user_fn\n    1\n  end\nend")
      my_node_name_range = range_of(src, "MyNode")
      user_fn_range = range_of(src, "def user_fn\n    1\n  end")
      user_fn_name_range = TextRange.new(user_fn_range.start + 4_u32, user_fn_range.start + 11_u32)

      my_node_item = Items::Item.new(
        Items::ItemKind::Class,
        "MyNode",
        node_call_range,
        my_node_name_range,
        origin: Items::Origin::Macro,
        header: Items::TypeHeader.new(["MyNode"], false, [] of String, nil, nil, false, nil),
      )
      user_fn_item = Items::Item.new(
        Items::ItemKind::Def,
        "user_fn",
        user_fn_range,
        user_fn_name_range,
        origin: Items::Origin::Macro,
        signature: Items::Signature.new([] of Items::Param, nil, [] of String, nil, false, false, nil),
      )
      user_fn_item.exact_source = true
      my_node_id = map.declare_namespace(file, my_node_item)
      map.add_member(my_node_id, file, user_fn_item)
      map.expansions.add(
        file,
        node_call_range,
        "node",
        dummy_macro_site(file, "node"),
        "class MyNode\n  def user_fn\n    1\n  end\nend",
        Macros::SpanMap.new(file, node_call_range),
        root_items: [my_node_item],
        mapped_namespaces: [{file, user_fn_range, my_node_id}],
      )

      # Two synthesized methods sharing the same `DSL.define` call_range.
      foo_id = map.lookup_path("Foo").not_nil!
      dsl_call_range = range_of(src, "DSL.define")
      alpha = Items::Item.new(
        Items::ItemKind::Def,
        "alpha",
        dsl_call_range,
        dsl_call_range,
        origin: Items::Origin::Macro,
        signature: Items::Signature.new([] of Items::Param, nil, [] of String, nil, false, false, nil),
      )
      beta = Items::Item.new(
        Items::ItemKind::Def,
        "beta",
        dsl_call_range,
        dsl_call_range,
        origin: Items::Origin::Macro,
        signature: Items::Signature.new([] of Items::Param, nil, [] of String, nil, false, false, nil),
      )
      exp = map.expansions.add(
        file,
        dsl_call_range,
        "DSL.define",
        dummy_macro_site(file, "define"),
        "def alpha; 1; end\ndef beta; 2; end",
        Macros::SpanMap.new(file, dsl_call_range),
        root_items: [alpha, beta],
      )
      alpha.expansion = {exp.id, TextRange.new(0_u32, 17_u32)}
      beta.expansion = {exp.id, TextRange.new(18_u32, 34_u32)}
      map.add_member(foo_id, file, alpha)
      map.add_member(foo_id, file, beta)
      map.invalidate_caches

      bodies = IDE::Bodies.new(state)
      typing = IDE::Typing.new(map, vfs)
      ctx = IDE::References::Context.new(state, bodies, typing)
      refs = IDE::References.new(index, ->(f : FileId) { f == file ? ctx : nil })

      # Exact-source `def user_fn`: MethodTarget (not AccessorTarget) and finds declaration + call.
      call_user_fn = src.byte_index("MyNode.new.user_fn").not_nil!.to_u32 + 12_u32
      t_user = refs.target_at(ctx, call_user_fn).not_nil!
      t_user.should be_a(IDE::MethodTarget)
      found_user = refs.find(t_user, file)
      found_user.any? { |r| r.declaration && r.range == user_fn_name_range }.should be_true
      found_user.any? { |r| !r.declaration && r.range.contains?(call_user_fn) }.should be_true

      # Synthesized `Foo#alpha`: MethodTarget (not AccessorTarget merged with `beta`).
      call_alpha = src.byte_index("Foo.new.alpha").not_nil!.to_u32 + 9_u32
      t_alpha = refs.target_at(ctx, call_alpha).not_nil!
      t_alpha.should be_a(IDE::MethodTarget)
      t_alpha.name.should eq "alpha"
    end
  end

  it "skips synthesized macro ivars in inlay hints while keeping built-in accessors" do
    src = <<-CR
      class Object; end
      class Reference < Object; end
      class Value < Object; end
      struct Number < Value; end
      struct Int < Number; end
      struct Int32 < Int; end
      class String < Reference; end

      class Foo
        property name = "hello"
        DSL.define_ivar
      end
      CR

    vfs = VFS.new
    state = vfs.open(VFS.uri_for("/tmp/exp_hints_test.cr"), src, 1_i64)
    file = state.id

    map = Semantics::DefMap.new
    map.add_file(file, Items::Lower.lower(state.tree))

    foo_id = map.lookup_path("Foo").not_nil!
    dsl_range = range_of(src, "DSL.define_ivar")
    synth_ivar = Items::Item.new(
      Items::ItemKind::InstanceVar,
      "@count",
      dsl_range,
      dsl_range,
      origin: Items::Origin::Macro,
      detail: "1",
      initializer: true,
    )
    exp = map.expansions.add(
      file,
      dsl_range,
      "DSL.define_ivar",
      dummy_macro_site(file, "define_ivar"),
      "@count = 1",
      Macros::SpanMap.new(file, dsl_range),
      root_items: [synth_ivar],
    )
    synth_ivar.expansion = {exp.id, TextRange.new(0_u32, 10_u32)}
    map.add_member(foo_id, file, synth_ivar)

    bodies = IDE::Bodies.new(state)
    typing = IDE::Typing.new(map, vfs)
    type_info = IDE::TypeInfo.new(state, bodies, typing)
    hints = type_info.inlay_hints(TextRange.new(0_u32, src.bytesize.to_u32))

    # built-in `property name = "hello"` gets its `: String` hint.
    name_end = range_of(src, "name = \"hello\"").start + 4_u32
    hints.any? { |h| h.offset == name_end && h.label == " : String" }.should be_true
    # Synthesized macro ivar does NOT attach a bogus hint to `DSL.define_ivar`.
    hints.any? { |h| h.offset == dsl_range.end }.should be_false
  end
end

describe "document and workspace symbols after expansion" do
  it "keeps raw and generated fallback symbols hidden across positions-only and DSL edits" do
    src = <<-CR
      macro dsl(&block)
        {{yield}}
      end

      dsl do
        def body
          321
        end
      end

      class Host
        {% if @type.class? %}
          def from_true
            1
          end
        {% else %}
          def from_false
            2
          end
        {% end %}
      end

      macro getter(name)
        def {{name.id}}_custom
          1
        end
      end

      class Box
        getter title
      end

      macro wrap
        {% verbatim do %}
          class Nested
            getter nested_title
            {% if @type.module? %}
              def nested_ghost; end
            {% end %}
          end
        {% end %}
      end
      wrap
      CR
    with_temp_project({
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => src,
    }) do |root|
      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      index = Workspace::Index.new(proj, vfs)
      index.load(workers: 1)
      app = File.join(root, "src/app.cr")
      uri = VFS.uri_for(app)
      map = index.def_map
      padded = "# Before the suppressed calls.\n\n" + src
      [src, padded, padded.sub("321", "321 + 123")].each_with_index do |text, version|
        state = vfs.open(uri, text, (version + 1).to_i64)
        index.update(state).should be_false
        index.def_map.should be map
        syms = IDE::Analysis.new(state, index).document_symbols
        syms.find! { |s| s.name == "Host" }.children.map(&.name).should eq ["from_true"]
        syms.find! { |s| s.name == "Box" }.children.map(&.name).should eq ["title_custom"]
        syms.find! { |s| s.name == "Nested" }.children.map(&.name).should eq ["nested_title_custom"]

        names = IDE::Analysis.workspace_symbols([index], "").map(&.name)
        %w(from_true title_custom nested_title_custom).each { |name| names.should contain(name) }
        %w(from_false title nested_title nested_ghost).each { |name| names.should_not contain(name) }
      end
      index.rebuilds.should eq 1
    end
  end

  it "finds macro-generated types from a built spec view" do
    with_temp_project({
      "shard.yml"           => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr"          => "class App\nend\n",
      "spec/spec_helper.cr" => "class SpecHelper\nend\n",
      "spec/gen_spec.cr"    => <<-CR,
        require "./spec_helper"
        macro make_spec_type
          class SpecOnlyType
          end
        end
        make_spec_type
        CR
    }) do |root|
      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      index = Workspace::Index.new(proj, vfs)
      index.load(workers: 1)
      spec_id = vfs.id_for(VFS.uri_for(File.join(root, "spec/gen_spec.cr")))
      index.def_map.lookup_path("SpecOnlyType").should be_nil
      index.def_map_for(spec_id).lookup_path("SpecOnlyType").should_not be_nil
      found = IDE::Analysis.workspace_symbols([index], "SpecOnlyType")
      found.map(&.name).should eq ["SpecOnlyType"]
    end
  end

  it "attributes sibling classes from one macro call to their own owners" do
    src = <<-CR
        class BaseA
          # Alpha doc.
          def foo
          end
        end

        class BaseB
          # Beta doc.
          def foo
          end
        end

        class Host
          macro emit
            class A < BaseA
              def foo
                1
              end
            end
            class B < BaseB
              def foo
                2
              end
            end
          end
          emit
        end
        CR
    with_temp_project({
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => src,
    }) do |root|
      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      index = Workspace::Index.new(proj, vfs)
      index.load(workers: 1)
      map = index.def_map
      host = map.lookup_path("Host").not_nil!
      a = map.lookup_path("Host::A").not_nil!
      b = map.lookup_path("Host::B").not_nil!
      a_foo = map.lookup_member(a, "foo").first
      b_foo = map.lookup_member(b, "foo").first
      a_doc = IDE::Docs.for(map, a_foo).not_nil!
      b_doc = IDE::Docs.for(map, b_foo).not_nil!
      a_doc.should contain("Alpha doc.")
      a_doc.should contain("BaseA")
      b_doc.should contain("Beta doc.")
      b_doc.should contain("BaseB")
      a_doc.should_not eq b_doc

      exp = map.expansions.expansions.find! { |e| e.macro_name == "emit" }
      exp.owner_ns.should eq host

      ws_a = IDE::Analysis.workspace_symbols([index], "A").find! { |s| s.name == "A" }
      ws_a.container.should eq "Host"
      ws_b = IDE::Analysis.workspace_symbols([index], "B").find! { |s| s.name == "B" }
      ws_b.container.should eq "Host"
      # Both defs share the call's name range, so the symbol index keeps one.
      # Its container is still `Host::A` or `Host::B` from `exp.owner_ns`.
      foos = IDE::Analysis.workspace_symbols([index], "foo").select { |s| s.container.try(&.starts_with?("Host::")) }
      containers = foos.map { |s| s.container || "" }.uniq
      containers.empty?.should be_false
      containers.each { |c| ["Host::A", "Host::B"].includes?(c).should be_true }
    end
  end
end
