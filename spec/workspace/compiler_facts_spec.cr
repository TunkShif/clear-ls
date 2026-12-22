require "../spec_helper"
require "file_utils"

include ClearLS

private def with_facts_project(files : Hash(String, String), &)
  root = File.tempname("clear-ls-facts")
  files.each do |rel, text|
    full = File.join(root, rel)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, text)
  end
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

private def fact_at(path : String, text : String, needle : String, header : String, *, owner : String, body : String? = nil, after : Int32 = 0) : Compiler::Exporter::MethodFact
  off = text.byte_index(needle, after).not_nil!.to_u32
  pt = LineIndex.new(text).point(off)
  Compiler::Exporter::MethodFact.new(
    owner: owner,
    class_level: false,
    visibility: "public",
    file: path,
    line: pt.line.to_i + 1,
    column: pt.column.to_i + 1,
    header: header,
    body: body,
  )
end

describe "CompilerFacts macro fallback" do
  it "keeps distinct overloads and types a def whose body is still a macro" do
    src = <<-CR
      class Object
      end
      class Reference < Object
      end
      class String < Reference
      end
      struct Value
      end
      struct Number < Value
      end
      struct Int < Number
      end
      struct Int32 < Int
      end

      macro gen
        def parsed
          {% verbatim do %}
            {% for ivar in @type.instance_vars %}
              {{ ivar.id }}
            {% end %}
          {% end %}
        end
        def only_one(x)
          x
        end
      end

      class Foo
        gen
      end

      class Bar
        def keep(x)
          x
        end
      end

      def use(f : Foo)
        v = f.parsed
        v
      end
      CR
    with_facts_project({
      "shard.yml"  => "name: facts\ntargets:\n  facts:\n    main: src/app.cr\n",
      "src/app.cr" => src,
    }) do |root|
      app = File.join(root, "src/app.cr")
      text = File.read(app)
      gen_at = text.byte_index("class Foo").not_nil!
      facts = Workspace::CompilerFacts.new([
        fact_at(app, text, "gen", "parsed()", owner: "Foo", body: "7", after: gen_at),
        fact_at(app, text, "gen", "only_one(x)", owner: "Foo", body: "999", after: gen_at),
        fact_at(app, text, "gen", "also_two(x, y)", owner: "Foo", body: "1", after: gen_at),
        fact_at(app, text, "def keep", "keep(x, y)", owner: "Bar", body: "1"),
      ], [] of Compiler::Exporter::IvarFact)

      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      index = Workspace::Index.new(proj, vfs)
      index.facts = facts
      index.load(workers: 1)
      map = index.def_map
      foo = map.lookup_path("Foo").not_nil!
      bar = map.lookup_path("Bar").not_nil!

      parsed = map.lookup_member(foo, "parsed")
      parsed.size.should eq 1
      parsed.first.item.origin.macro?.should be_true
      map.attached_facts[parsed.first.item.object_id].should eq({"7", "parsed()"})
      parsed.first.item.fact_body.should be_nil

      only = map.lookup_member(foo, "only_one")
      only.size.should eq 1
      only.first.item.origin.macro?.should be_true
      map.attached_facts[only.first.item.object_id]?.should be_nil

      also = map.lookup_member(foo, "also_two")
      also.size.should eq 1
      also.first.item.origin.compiler?.should be_true

      keep = map.lookup_member(bar, "keep")
      keep.size.should eq 1
      keep.first.item.origin.source?.should be_true

      exp = map.expansions.for_file(vfs.id_for(VFS.uri_for(app))).find! { |e| e.macro_name == "gen" }
      exp.text.should contain("{%")

      state = vfs.open(VFS.uri_for(app), text, 1_i64)
      typing = IDE::Typing.new(map, vfs)
      bodies = IDE::Bodies.new(state)
      off = text.byte_index("v = f.parsed").not_nil!.to_u32
      body, inf = typing.infer_at(state, bodies, off).not_nil!
      binding = body.bindings.find! { |b| b.name == "v" }
      typing.table.to_s(inf.binding_type(binding.id)).should eq "Int32"
    end
  end

  it "attaches bodies to the matching overloads and to an exact-source yielded def" do
    src = <<-CR
      macro gen
        {% verbatim do %}
          def pick(x : Int32)
            {{ unresolved }}
          end
          def pick(x : String)
            {{ unresolved }}
          end
          def named(*, first : String)
            {{ unresolved }}
          end
          def named(*, second : String)
            {{ unresolved }}
          end
          def shifted(x, *args)
            {{ unresolved }}
          end
          def shifted(*args, x)
            {{ unresolved }}
          end
          def ambiguous
            {{ unresolved }}
          end
          def ambiguous
            {{ unresolved }}
          end
        {% end %}
      end

      macro forward
        {{ yield }}
      end

      class Foo
        gen
        forward do
          def yielded
            {{ unresolved }}
          end
        end
      end
      CR
    with_facts_project({
      "shard.yml"  => "name: facts\ntargets:\n  facts:\n    main: src/app.cr\n",
      "src/app.cr" => src,
    }) do |root|
      app = File.join(root, "src/app.cr")
      gen_at = src.byte_index("class Foo").not_nil!
      facts = Workspace::CompilerFacts.new([
        fact_at(app, src, "gen", "pick(arg : ::Int32)", owner: "Foo", body: "1", after: gen_at),
        fact_at(app, src, "gen", "pick(x : String)", owner: "Foo", body: %("str"), after: gen_at),
        fact_at(app, src, "gen", "pick(x : Float64)", owner: "Foo", body: "1.5", after: gen_at),
        fact_at(app, src, "gen", "named(*, first : String)", owner: "Foo", body: %("first"), after: gen_at),
        fact_at(app, src, "gen", "named(*, second : String)", owner: "Foo", body: %("second"), after: gen_at),
        fact_at(app, src, "gen", "shifted(x, *args)", owner: "Foo", body: "2", after: gen_at),
        fact_at(app, src, "gen", "shifted(*args, x)", owner: "Foo", body: "3", after: gen_at),
        fact_at(app, src, "gen", "ambiguous()", owner: "Foo", body: "4", after: gen_at),
        fact_at(app, src, "def yielded", "yielded()", owner: "Foo", body: "5", after: gen_at),
      ], [] of Compiler::Exporter::IvarFact)

      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      index = Workspace::Index.new(proj, vfs)
      index.facts = facts
      index.load(workers: 1)
      map = index.def_map
      foo = map.lookup_path("Foo").not_nil!
      vfs.open(VFS.uri_for(app), src, 1_i64)
      typing = IDE::Typing.new(map, vfs)

      picks = map.lookup_member(foo, "pick")
      picks.size.should eq 3
      int_pick = picks.find! { |s| s.item.signature.not_nil!.params.first.restriction == "Int32" }
      str_pick = picks.find! { |s| s.item.signature.not_nil!.params.first.restriction == "String" }
      int_pick.item.range.should eq str_pick.item.range
      map.attached_facts[int_pick.item.object_id].should eq({"1", "pick(arg : ::Int32)"})
      map.attached_facts[str_pick.item.object_id].should eq({"\"str\"", "pick(x : String)"})
      typing.def_node(int_pick).not_nil!.text.should contain("\n1\n")
      typing.def_node(str_pick).not_nil!.text.should contain(%(\n"str"\n))
      picks.find!(&.item.origin.compiler?).item.fact_body.should eq "1.5"

      named = map.lookup_member(foo, "named")
      named.size.should eq 2
      named.each do |site|
        name = site.item.signature.not_nil!.params.last.call_name
        map.attached_facts[site.item.object_id][0].should eq %("#{name}")
      end

      shifted = map.lookup_member(foo, "shifted")
      shifted.size.should eq 2
      shifted.each do |site|
        has_leading_splat = site.item.signature.not_nil!.params.first.kind.splat?
        map.attached_facts[site.item.object_id][0].should eq(has_leading_splat ? "3" : "2")
      end

      ambiguous = map.lookup_member(foo, "ambiguous")
      ambiguous.size.should eq 2
      ambiguous.each do |site|
        map.attached_facts[site.item.object_id]?.should be_nil
      end

      yielded = map.lookup_member(foo, "yielded").first
      yielded.item.exact_source?.should be_true
      map.attached_facts[yielded.item.object_id].should eq({"5", "yielded()"})
      typing.def_node(yielded).not_nil!.text.should contain("\n5\n")
      yielded.item.fact_body.should be_nil

      other_view = Semantics::DefMap.new
      other_foo = other_view.declare_namespace(yielded.file, map[foo].sites.first.item)
      other_view.add_member(other_foo, yielded.file, yielded.item)
      other_site = other_view.lookup_member(other_foo, "yielded").first
      IDE::Typing.new(other_view, vfs).def_node(other_site).not_nil!.text.should contain("{{ unresolved }}")
    end
  end

  it "keeps source-def and new/initialize dedup when the compiler overload shape differs" do
    text = "class Foo\n  def keep(x)\n  end\n  def initialize(x)\n  end\nend\n"
    map = Semantics::DefMap.new
    file = FileId.new(0)
    map.add_file(file, Items::Lower.lower(Syntax::Parser.new.parse(text)))
    facts = Workspace::CompilerFacts.new([
      Compiler::Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 2, 3, "keep(x, y)"),
      Compiler::Exporter::MethodFact.new("Foo", true, "public", "/w/a.cr", 4, 3, "new(x)"),
      Compiler::Exporter::MethodFact.new("Foo", true, "public", "/w/a.cr", 4, 3, "new(x, y)"),
    ], [] of Compiler::Exporter::IvarFact)
    facts.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 0
    foo = map[map.lookup_path("Foo").not_nil!]
    foo.members["keep"].size.should eq 1
    foo.members["self.new"]?.should be_nil
  end

  it "prepares headers idempotently and applies them cleanly" do
    text = "class Foo\n  {% for n in %w(alpha beta) %}\n    def {{n.id}}(x : Int32) : Int32; x; end\n  {% end %}\nend\n"
    map = Semantics::DefMap.new
    file = FileId.new(0)
    map.add_file(file, Items::Lower.lower(Syntax::Parser.new.parse(text)))

    empty = Workspace::CompilerFacts.new
    empty.prepared?.should be_false
    empty.prepare.should be empty
    empty.prepared?.should be_true
    empty.prepare.prepared?.should be_true

    facts = Workspace::CompilerFacts.new([
      fact_at(path: "/w/a.cr", text: text, needle: "{% for", header: "alpha(x : Int32) : Int32", owner: "Foo", body: "x"),
      fact_at(path: "/w/a.cr", text: text, needle: "{% for", header: "beta(x : Int32) : Int32", owner: "Foo", body: "x"),
    ])
    facts.prepared?.should be_false
    facts.prepare.should be facts
    facts.prepared?.should be_true
    facts.prepare.should be facts

    facts.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 2
    foo = map[map.lookup_path("Foo").not_nil!]
    foo.members["alpha"].size.should eq 1
    foo.members["beta"].size.should eq 1
  end

  it "pre-filters plain source defs while preserving macros, inline macros, yielded defs, and missing initializers" do
    src = <<-CR
      macro forward
        {{ yield }}
      end

      macro make_new
        def self.new
          "custom"
        end
      end

      class Foo
        getter prop : Int32
        delegate size, to: @items

        def plain(x : Int32) : Int32
          {% if true %}
            x
          {% end %}
        end

        def self.cls_plain : Int32
          1
        end

        def +(other : Int32) : Int32
          other
        end

        def initialize(@items : Array(Int32))
        end

        {% for n in %w(gen_a) %}
          def {{n.id}} : Int32; 1; end
        {% end %}

        {% begin %}
          def static_begin : Int32; 2; end
        {% end %}

        {% if flag?(:custom_flag) %}
          def flagged : Int32; 3; end
        {% end %}

        {% if Foo %}
          def dynamic_if : Int32; 4; end
        {% end %}

        forward do
          def yielded
            {{ unresolved }}
          end
        end
      end

      class Custom
        make_new
      end

      lib CLib
        fun c_fn(x : Int32) : Int32
      end
      CR
    path = "/w/project.cr"
    tree = Items::Lower.lower(Syntax::Parser.new.parse(src))
    foo_at = src.byte_index("class Foo").not_nil!
    custom_at = src.byte_index("class Custom").not_nil!
    clib_at = src.byte_index("lib CLib").not_nil!

    make_fact = ->(needle : String, header : String, owner : String, cls : Bool, after : Int32, file_path : String, body : String?) do
      off = src.byte_index(needle, after).not_nil!.to_u32
      pt = LineIndex.new(src).point(off)
      Compiler::Exporter::MethodFact.new(
        owner: owner,
        class_level: cls,
        visibility: "public",
        file: file_path,
        line: pt.line.to_i + 1,
        column: pt.column.to_i + 1,
        header: header,
        body: body,
      )
    end

    all_methods = [
      # Dropped: plain Origin::Source defs, initialize + compiler-generated new, lib fun
      make_fact.call("def plain", "plain(x : Int32) : Int32", "Foo", false, foo_at, path, nil),
      make_fact.call("def self.cls_plain", "cls_plain() : Int32", "Foo", true, foo_at, path, nil),
      make_fact.call("def +", "+(other : Int32) : Int32", "Foo", false, foo_at, path, nil),
      make_fact.call("def initialize", "initialize(items : Array(Int32))", "Foo", false, foo_at, path, nil),
      make_fact.call("def initialize", "new(items : Array(Int32))", "Foo", true, foo_at, path, nil),
      make_fact.call("fun c_fn", "c_fn(x : Int32) : Int32", "CLib", true, clib_at, path, nil),
      # Kept: mismatched class_level at source def
      make_fact.call("def self.cls_plain", "cls_plain() : Int32", "Foo", false, foo_at, path, nil),
      # Kept: macro calls (built-in getter, delegate, custom make_new)
      make_fact.call("getter prop", "prop() : Int32", "Foo", false, foo_at, path, nil),
      make_fact.call("delegate size", "size(*args, **options)", "Foo", false, foo_at, path, "@items.size(*args, **options)"),
      make_fact.call("make_new", "new()", "Custom", true, custom_at, path, %("custom")),
      # Kept: inline macros, static begin (location at `{%`), flagged def, dynamic if
      make_fact.call("{% for", "gen_a() : Int32", "Foo", false, foo_at, path, "1"),
      make_fact.call("{% begin %}", "static_begin() : Int32", "Foo", false, foo_at, path, "2"),
      make_fact.call("def flagged", "flagged() : Int32", "Foo", false, foo_at, path, "3"),
      make_fact.call("def dynamic_if", "dynamic_if() : Int32", "Foo", false, foo_at, path, "4"),
      # Kept: exact_source yielded def inside MacroCall block
      make_fact.call("def yielded", "yielded()", "Foo", false, foo_at, path, "42"),
      # Kept: unindexed / unreadable file
      make_fact.call("def plain", "plain(x : Int32) : Int32", "Foo", false, foo_at, "/w/unindexed.cr", nil),
    ]

    kept = Workspace::CompilerFacts.filter_source_defs(all_methods, ->(p : String) do
      p == path ? {src, tree} : nil
    end)

    kept.map { |f| {f.file, f.owner, f.class_level, f.header} }.should eq [
      {path, "Foo", false, "cls_plain() : Int32"},
      {path, "Foo", false, "prop() : Int32"},
      {path, "Foo", false, "size(*args, **options)"},
      {path, "Custom", true, "new()"},
      {path, "Foo", false, "gen_a() : Int32"},
      {path, "Foo", false, "static_begin() : Int32"},
      {path, "Foo", false, "flagged() : Int32"},
      {path, "Foo", false, "dynamic_if() : Int32"},
      {path, "Foo", false, "yielded()"},
      {"/w/unindexed.cr", "Foo", false, "plain(x : Int32) : Int32"},
    ]

    # End-to-end check: filtered facts still attach compiler body to an exact_source yielded def.
    with_facts_project({
      "shard.yml"  => "name: facts\ntargets:\n  facts:\n    main: src/app.cr\n",
      "src/app.cr" => src,
    }) do |root|
      app = File.join(root, "src/app.cr")
      app_tree = Items::Lower.lower(Syntax::Parser.new.parse(src))
      app_facts = [
        fact_at(app, src, "def plain", "plain(x : Int32) : Int32", owner: "Foo", after: foo_at),
        fact_at(app, src, "def yielded", "yielded()", owner: "Foo", body: "42", after: foo_at),
      ]
      filtered = Workspace::CompilerFacts.filter_source_defs(app_facts, ->(p : String) { p == app ? {src, app_tree} : nil })
      filtered.map(&.header).should eq ["yielded()"]

      vfs = VFS.new
      proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
      index = Workspace::Index.new(proj, vfs)
      index.facts = Workspace::CompilerFacts.new(filtered).prepare
      index.load(workers: 1)
      map = index.def_map
      foo = map.lookup_path("Foo").not_nil!
      yielded = map.lookup_member(foo, "yielded").first
      yielded.item.exact_source?.should be_true
      map.attached_facts[yielded.item.object_id].should eq({"42", "yielded()"})
    end
  end

  it "deduplicates stdlib and project compiler ivars while preserving ancestor suppression and reopened stdlib ivars" do
    stdlib_src = <<-CR
      class Object
      end
      class Reference < Object
      end
      class StdBase < Reference
        @shared = 1
        @widened = 1
      end
      CR
    project_src = <<-CR
      class StdBase
        @added_in_project = "extra"
      end

      class ProjectSub < StdBase
      end

      class ProjectOnlySub < StdBase
      end
      CR
    map = Semantics::DefMap.new
    std_file = FileId.new(0)
    proj_file = FileId.new(1)
    map.add_file(std_file, Items::Lower.lower(Syntax::Parser.new.parse(stdlib_src)))
    map.add_file(proj_file, Items::Lower.lower(Syntax::Parser.new.parse(project_src)))

    stdlib_facts = Workspace::CompilerFacts.new(
      [] of Compiler::Exporter::MethodFact,
      [
        Compiler::Exporter::IvarFact.new("StdBase", "@shared", "Int32"),
        Compiler::Exporter::IvarFact.new("StdBase", "@widened", "Int32"),
      ],
    )
    project_facts = Workspace::CompilerFacts.new(
      [] of Compiler::Exporter::MethodFact,
      [
        # Same stdlib ivar repeated by project export -> must not duplicate.
        Compiler::Exporter::IvarFact.new("StdBase", "@shared", "Int32"),
        # Reopened stdlib type gaining a union branch -> preserved.
        Compiler::Exporter::IvarFact.new("StdBase", "@widened", "(Int32 | String)"),
        # Reopened stdlib type gaining a brand-new ivar -> added.
        Compiler::Exporter::IvarFact.new("StdBase", "@added_in_project", "String"),
        # Subclass inheriting ivars from StdBase (present in project export AND stdlib export) -> suppressed.
        Compiler::Exporter::IvarFact.new("ProjectSub", "@shared", "Int32"),
        Compiler::Exporter::IvarFact.new("ProjectSub", "@added_in_project", "String"),
        # Subclass inheriting an ivar only listed on StdBase in stdlib_facts -> still suppressed.
        Compiler::Exporter::IvarFact.new("ProjectOnlySub", "@shared", "Int32"),
      ],
    )

    file_id = ->(p : String) { p == "/std.cr" ? std_file : proj_file }
    text_fn = ->(p : String) { (p == "/std.cr" ? stdlib_src : project_src).as(String?) }

    stdlib_facts.apply(map, file_id, text_fn).should eq 2
    project_facts.apply(map, file_id, text_fn).should eq 2

    std_base = map[map.lookup_path("StdBase").not_nil!]
    shared_compiler = std_base.members["@shared"].select(&.item.origin.compiler?)
    shared_compiler.size.should eq 1
    shared_compiler.first.item.detail.should eq "Int32"

    added_compiler = std_base.members["@added_in_project"].select(&.item.origin.compiler?)
    added_compiler.size.should eq 1
    added_compiler.first.item.detail.should eq "String"

    widened_compiler = std_base.members["@widened"].select(&.item.origin.compiler?)
    widened_compiler.map(&.item.detail).should eq ["Int32", "(Int32 | String)"]

    map[map.lookup_path("ProjectSub").not_nil!].members["@shared"]?.should be_nil
    map[map.lookup_path("ProjectSub").not_nil!].members["@added_in_project"]?.should be_nil
    map[map.lookup_path("ProjectOnlySub").not_nil!].members["@shared"]?.should be_nil
  end

  it "collects missing_owner, missing_member (classified by macro/inline/hook span), and attached_body in FactsDelta" do
    src = <<-CR
      module Mix
      end

      class Box
        include Mix
        custom_dsl :foo
        {% for n in [:a] %}
          def from_loop; end
        {% end %}
        def plain; end
      end
      CR
    tree = Items::Lower.lower(Syntax::Parser.new.parse(src))
    map = Semantics::DefMap.new
    fid = FileId.new(1_u32)
    map.add_file(fid, tree)

    # Simulate an already-expanded macro def whose body still needs a compiler fact body.
    box_id = map.lookup_path("Box").not_nil!
    dsl_call = tree.items.find { |i| i.name == "Box" }.not_nil!.macro_calls.first
    macro_def = Items::Item.new(
      Items::ItemKind::Def, "attached_m", dsl_call.range, dsl_call.range,
      origin: Items::Origin::Macro,
      signature: Items::Signature.new([] of Items::Param, nil, [] of String, nil, false, false, nil),
    )
    map.add_synthetic(box_id, fid, macro_def)

    facts = Workspace::CompilerFacts.new(
      [
        # 1. Missing owner (visible file)
        Compiler::Exporter::MethodFact.new("GhostClass", false, "public", "/app.cr", 1, 1, "ghost()"),
        # 2. Missing member inside MacroCall span (`custom_dsl :foo` on line 6)
        Compiler::Exporter::MethodFact.new("Box", false, "public", "/app.cr", 6, 3, "gen_foo()"),
        # 3. Missing member inside InlineMacro span (`{% for ... %}` on line 7)
        Compiler::Exporter::MethodFact.new("Box", false, "public", "/app.cr", 7, 3, "gen_loop()"),
        # 4. Missing member inside hook mixin span (`include Mix` on line 5)
        Compiler::Exporter::MethodFact.new("Box", false, "public", "/app.cr", 5, 3, "from_mix()"),
        # 5. Missing member outside macro/inline/hook spans (line 10 `def plain`)
        Compiler::Exporter::MethodFact.new("Box", false, "public", "/app.cr", 10, 3, "extra_plain()"),
        # 6. Attached body on macro-origin def `attached_m` (line 6)
        Compiler::Exporter::MethodFact.new("Box", false, "public", "/app.cr", 6, 3, "attached_m()", body: "42"),
        # 7. Already declared plain def (not a delta)
        Compiler::Exporter::MethodFact.new("Box", false, "public", "/app.cr", 10, 3, "plain()"),
      ],
      [] of Compiler::Exporter::IvarFact,
    )

    delta = Workspace::FactsDelta.new(detailed: true)
    file_id = ->(_p : String) { fid }
    text_fn = ->(_p : String) { src.as(String?) }
    tree_fn = ->(id : FileId) { id == fid ? tree : nil }

    facts.apply(map, file_id, text_fn, Set{fid}, delta: delta, file_tree: tree_fn).should eq 4

    delta.missing_owner_count.should eq 1
    delta.missing_member_count.should eq 4
    delta.missing_member_macro_count.should eq 3
    delta.attached_body_count.should eq 1
    delta.summary.should eq "missing_owner=1 missing_member=4 (macro=3, other=1) attached_body=1"

    by_name = delta.entries.to_h { |e| {e.name, e} }
    by_name["ghost"].kind.should eq Workspace::FactsDelta::Kind::MissingOwner
    by_name["gen_foo"].span_kind.should eq "macro_call"
    by_name["gen_foo"].span_label.should eq "custom_dsl"
    by_name["gen_loop"].span_kind.should eq "inline_macro"
    by_name["gen_loop"].span_label.should eq "{% for %}"
    by_name["from_mix"].span_kind.should eq "hook_mixin"
    by_name["from_mix"].span_label.should eq "include Mix"
    by_name["extra_plain"].span_kind.should eq "other"
    by_name["attached_m"].kind.should eq Workspace::FactsDelta::Kind::AttachedBody
    by_name["attached_m"].span_kind.should eq "macro_call"
    by_name["attached_m"].span_label.should eq "custom_dsl"

    # Counts-only mode (`detailed: false`) records identical counts without allocating entries.
    counts_only = Workspace::FactsDelta.new(detailed: false)
    map2 = Semantics::DefMap.new
    map2.add_file(fid, tree)
    map2.add_synthetic(box_id, fid, macro_def)
    facts.apply(map2, file_id, text_fn, Set{fid}, delta: counts_only, file_tree: tree_fn).should eq 4
    counts_only.summary.should eq delta.summary
    counts_only.entries.should be_empty
  end

  it "skips strings and comments when finding macro block end" do
    src = <<-CR
      {% begin %}
        x = "{% end %}"
        # {% end %}
        def foo; 1; end
      {% end %}
      CR
    end_off = Workspace::CompilerFacts.macro_block_end(src, 0_u32)
    end_off.should eq src.bytesize.to_u32
  end
end
