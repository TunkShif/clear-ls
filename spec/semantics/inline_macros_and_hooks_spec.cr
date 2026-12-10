require "../spec_helper"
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
  )
  map = builder.build(roots.map { |r| path_to_id[r] })
  {map, builder, path_to_id, id_to_tree}
end

private def mem(map : DefMap, type_name : String, name : String) : Array(Site)
  id = map.lookup_path(type_name).not_nil!
  map[id].members[name]? || [] of Site
end

private def prog(map : DefMap, name : String) : Array(Site)
  map[DefMap::PROGRAM].members[name]? || [] of Site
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
        {% for i in 1..501 %}
          macro finished
            F_{{i}} = 1
          end
        {% end %}
      end
      burst
      CR
    capped, builder, _, _ = build_in_memory({"/proj/cap.cr" => cap}, ["/proj/cap.cr"])
    prog(capped, "F_1").size.should eq 1
    prog(capped, "F_500").size.should eq 1
    prog(capped, "F_501").should be_empty
    builder.expansion_count.should eq 501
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
