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
end
