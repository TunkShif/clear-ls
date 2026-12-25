require "../spec_helper"
require "../../src/clear_ls/semantics/decl_host"
require "../macros/support"

include ClearLS
include ClearLS::Semantics

private def parse_and_loader(files : Hash(FileId, String)) : {Hash(FileId, Syntax::Tree), Proc(Site, Syntax::Node?)}
  parser = Syntax::Parser.new
  trees = {} of FileId => Syntax::Tree
  files.each { |fid, src| trees[fid] = parser.parse(src) }
  loader = ->(site : Site) : Syntax::Node? do
    tree = trees[site.file]? || return nil
    r = site.item.range
    node = tree.node_at(r.start, r.end, named: true)
    while n = node
      return n if (n.kind.method_def? || n.kind.const_assign? || n.kind.macro_def?) && n.range == r
      node = n.parent
    end
    nil
  end
  {trees, loader}
end

private def expand_snippet(
  macro_src : String,
  call_src : String,
  host : DeclHost,
  call_file : FileId = FileId.new(0_u32),
) : Macros::SpanResult
  parser = Syntax::Parser.new
  macro_tree = parser.parse(macro_src)
  call_tree = parser.parse(call_src)
  macro_def = macro_tree.root.named_children.find(&.kind.macro_def?).not_nil!
  call_node = call_tree.root.named_children.first
  Macros::Expander.new(host).expand_with_spans(macro_def, call_node, "test.cr", call_file)
end

private def dummy_site(file : FileId, name : String = "m") : Site
  item = Items::Item.new(Items::ItemKind::Macro, name, TextRange.new(0_u32, 1_u32), TextRange.new(0_u32, 1_u32))
  Site.new(file, item)
end

describe "DefMap mapped namespaces and incremental helpers" do
  it "uses Expansion#mapped_namespaces as innermost namespace and refreshes on positions_changed" do
    src = <<-CR
      class Outer
        node MyNode do
          def foo
            1
          end
        end
      end
      CR
    f = FileId.new(0_u32)
    parser = Syntax::Parser.new
    map = DefMap.new
    map.add_file(f, Items::Lower.lower(parser.parse(src)))

    outer = map.lookup_path("Outer").not_nil!
    call_start = src.byte_index("node MyNode").not_nil!.to_u32
    call_end = (src.byte_index("  end\nend").not_nil! + 5).to_u32
    call_range = TextRange.new(call_start, call_end)

    # Declare synthesized MyNode at call_range under Outer.
    my_node_item = Items::Item.new(
      Items::ItemKind::Class,
      "MyNode",
      call_range,
      call_range,
      origin: Items::Origin::Macro,
      header: Items::TypeHeader.new(["MyNode"], false, [] of String, nil, nil, false, nil),
    )
    my_node = map.declare_namespace(f, my_node_item, outer)

    # Register an expansion whose exact yield block range is smaller than call_range.
    body_start = src.byte_index("def foo").not_nil!.to_u32
    body_end = (src.byte_index("    end\n  end").not_nil! + 7).to_u32
    body_range = TextRange.new(body_start, body_end)

    exp = map.expansions.add(
      f,
      call_range,
      "node",
      dummy_site(f, "node"),
      "class MyNode\n  def foo\n    1\n  end\nend",
      Macros::SpanMap.new(f, call_range),
      mapped_namespaces: [{f, body_range, my_node}],
    )
    map.invalidate_caches

    # Inside `def foo`, namespace_at resolves to MyNode (innermost range).
    foo_offset = src.byte_index("1").not_nil!.to_u32
    map.namespace_at(f, foo_offset).should eq my_node
    # Outside the call inside Outer, namespace_at resolves to Outer.
    map.namespace_at(f, 0_u32).should eq outer

    # Also test nested mapped namespace winning over an outer call_range site.
    inner_item = Items::Item.new(
      Items::ItemKind::Class,
      "Inner",
      call_range,
      call_range,
      origin: Items::Origin::Macro,
      header: Items::TypeHeader.new(["Inner"], false, [] of String, nil, nil, false, nil),
    )
    inner = map.declare_namespace(f, inner_item, my_node)
    # Prime @namespace_sites cache before mutating mapped_namespaces.
    map.namespace_at(f, foo_offset).should eq my_node

    inner_range = TextRange.new(foo_offset - 2_u32, foo_offset + 2_u32)
    exp.mapped_namespaces << {f, inner_range, inner}
    map.positions_changed
    map.namespace_at(f, foo_offset).should eq inner
  end

  it "supports incremental statement-level helpers without recursing into children" do
    f = FileId.new(0_u32)
    src = <<-CR
      module Mixin
        def mixed; end
      end
      class Base
        def base_m; end
      end
      class Child < Base
        include Mixin
        def own_m; end
      end
      CR
    tree = Items::Lower.lower(Syntax::Parser.new.parse(src))
    map = DefMap.new

    mixin_item = tree.items[0]
    base_item = tree.items[1]
    child_item = tree.items[2]

    mixin_id = map.declare_namespace(f, mixin_item)
    base_id = map.declare_namespace(f, base_item)
    child_id = map.declare_namespace(f, child_item)

    # declare_namespace does NOT add children or includes yet.
    map.lookup_member(child_id, "own_m").should be_empty
    map.includes(child_id).should be_empty
    map.superclass(child_id).should eq base_id

    # Now add member and include incrementally.
    map.add_member(mixin_id, f, mixin_item.children[0])
    map.add_member(child_id, f, child_item.children[0])
    map.add_include(child_id, "Mixin", Site.new(f, child_item))

    map.includes(child_id).should eq [mixin_id]
    map.lookup_member(child_id, "own_m").size.should eq 1
    map.lookup_member(child_id, "mixed").size.should eq 1
  end
end

describe DeclHost do
  it "reflects @type properties, hierarchy, methods, constants, annotations, paths, flags, and Crystal::VERSION" do
    f0 = FileId.new(0_u32)
    src = <<-CR
      annotation Tag
      end

      class Object; end
      class Reference < Object; end
      class Value < Object; end
      struct Struct < Value; end

      module M1
      end

      module M2
        include M1
      end

      abstract class Base
        def base_fn : Int32
          1
        end
      end

      @[Tag("v1", flag: true)]
      class Child < Base
        include M2

        VAL = 42
        STR = "hello"

        def own_fn(x : Int32)
          x
        end

        def self.cls_fn
          :ok
        end
      end

      class GrandChild < Child
      end

      private struct Box(T, U)
      end

      enum Color
        Red = 1
      end

      module Outer
        class Shadow
        end

        module Inner
          Shadow = 99
          LOCAL = "inside"
        end
      end

      TOP_CONST = 7
      CR

    trees, loader = parse_and_loader({f0 => src})
    map = DefMap.new(Set{"linux", "custom_flag"})
    map.add_file(f0, Items::Lower.lower(trees[f0]))

    child = map.lookup_path("Child").not_nil!
    box = map.lookup_path("Box").not_nil!
    base = map.lookup_path("Base").not_nil!
    m1 = map.lookup_path("M1").not_nil!
    color = map.lookup_path("Color").not_nil!
    inner = map.lookup_path("Outer::Inner").not_nil!

    # 1. @type reflection on Child
    host = DeclHost.new(map, child, f0, flags: map.flags, crystal_version: "1.22.2", node_loader: loader)
    res = expand_snippet(<<-CR, "inspect_child", host, f0)
      macro inspect_child
        name={{@type.name}}
        short={{@type.name(generic_args: false)}}
        sup={{@type.superclass.name}}
        ancs={{@type.ancestors.map(&.name).join(",")}}
        lt={{@type < Base}}
        le={{@type <= Child}}
        gt={{Base > @type}}
        ge={{Base >= @type}}
        unrel={{@type < Color}}
        preds={{@type.class?}},{{@type.struct?}},{{@type.module?}},{{@type.enum?}},{{@type.abstract?}},{{@type.generic?}},{{@type.private?}}
        has_own={{@type.has_method?(:own_fn)}}
        has_base={{@type.has_method?(:base_fn)}}
        has_cls={{@type.class.has_method?(:cls_fn)}}
        has_inst_on_cls={{@type.class.has_method?(:own_fn)}}
        inst_back={{@type.class.instance == @type}}
        own_m={{@type.methods.map(&.name).join(",")}}
        all_m={{@type.all_methods.map(&.name).join(",")}}
        cls_m={{@type.class.methods.map(&.name).join(",")}}
        consts={{@type.constants.join(",")}}
        has_val={{@type.has_constant?(:VAL)}}
        val={{@type.constant(:VAL)}}
        str={{@type.constant("STR")}}
        miss={{@type.constant(:MISSING)}}
        subs={{@type.subclasses.map(&.name).join(",")}}
        ann0={{@type.annotation(Tag)[0]}}
        ann_flag={{@type.annotation(Tag)[:flag]}}
        anns_count={{@type.annotations(Tag).size}}
        all_anns={{@type.annotations.size}}
        flag_on={{flag?(:custom_flag)}}
        flag_off={{flag?(:missing_flag)}}
        ver={{Crystal::VERSION}}
      end
      CR
    res.ok?.should be_true, res.failure.try(&.message)
    out = res.text.not_nil!
    out.should contain("name=Child")
    out.should contain("short=Child")
    out.should contain("sup=Base")
    out.should contain(%(ancs="M2,M1,Base,Reference,Object"))
    out.should contain("lt=true")
    out.should contain("le=true")
    out.should contain("gt=true")
    out.should contain("ge=true")
    out.should contain("unrel=false")
    out.should contain("preds=true,false,false,false,false,false,false")
    out.should contain("has_own=true")
    out.should contain("has_base=true")
    out.should contain("has_cls=true")
    out.should contain("has_inst_on_cls=false")
    out.should contain("inst_back=true")
    out.should contain(%(own_m="own_fn"))
    out.should contain(%(all_m="own_fn,base_fn"))
    out.should contain(%(cls_m="cls_fn"))
    out.should contain(%(consts="VAL,STR"))
    out.should contain("has_val=true")
    out.should contain("val=42")
    out.should contain(%(str="hello"))
    out.should contain("miss=nil")
    out.should contain(%(subs="GrandChild"))
    out.should contain(%(ann0="v1"))
    out.should contain("ann_flag=true")
    out.should contain("anns_count=1")
    out.should contain("all_anns=1")
    out.should contain("flag_on=true")
    out.should contain("flag_off=false")
    out.should contain(%(ver="1.22.2"))

    # 2. Generic, struct, private, type_vars on Box(T, U)
    box_host = DeclHost.new(map, box, f0, node_loader: loader)
    box_res = expand_snippet(<<-CR, "inspect_box", box_host, f0)
      macro inspect_box
        full={{@type.name}}
        bare={{@type.name(generic_args: false)}}
        vars={{@type.type_vars.map(&.stringify).join(",")}}
        vars_cls={{@type.type_vars.first.class_name}}
        is_s={{@type.struct?}}
        is_g={{@type.generic?}}
        is_p={{@type.private?}}
        param_t={{T.name}}
      end
      CR
    box_res.ok?.should be_true, box_res.failure.try(&.message)
    box_out = box_res.text.not_nil!
    box_out.should contain("full=Box(T, U)")
    box_out.should contain("bare=Box")
    box_out.should contain(%(vars="T,U"))
    box_out.should contain(%(vars_cls="MacroId"))
    box_out.should contain("is_s=true")
    box_out.should contain("is_g=true")
    box_out.should contain("is_p=true")
    box_out.should contain("param_t=T")

    # 3. Abstract, subclasses, all_subclasses on Base
    base_host = DeclHost.new(map, base, f0, node_loader: loader)
    base_res = expand_snippet(<<-CR, "inspect_base", base_host, f0)
      macro inspect_base
        abs={{@type.abstract?}}
        direct={{@type.subclasses.map(&.name).join(",")}}
        all={{@type.all_subclasses.map(&.name).join(",")}}
      end
      CR
    base_res.ok?.should be_true, base_res.failure.try(&.message)
    base_res.text.not_nil!.should contain("abs=true")
    base_res.text.not_nil!.should contain(%(direct="Child"))
    base_res.text.not_nil!.should contain(%(all="Child,GrandChild"))

    # 4. Module, includers, all_includers on M1
    m1_host = DeclHost.new(map, m1, f0, node_loader: loader)
    m1_res = expand_snippet(<<-CR, "inspect_m1", m1_host, f0)
      macro inspect_m1
        mod={{@type.module?}}
        inc={{@type.includers.map(&.name).join(",")}}
        all_inc={{@type.all_includers.map(&.name).join(",")}}
      end
      CR
    m1_res.ok?.should be_true, m1_res.failure.try(&.message)
    m1_res.text.not_nil!.should contain("mod=true")
    m1_res.text.not_nil!.should contain(%(inc="M2"))
    m1_res.text.not_nil!.should contain(%(all_inc="M2,Child,GrandChild"))

    # 5. Enum predicate, metaclass equality, & top-level `main`
    color_host = DeclHost.new(map, color, f0, node_loader: loader)
    expand_snippet("macro m\n{{@type.enum?}}\nend", "m", color_host, f0).text.not_nil!.strip.should eq "true"
    expand_snippet("macro m\n{{@type == Color}} {{@type.class == Color.class}} {{@type != Color.class}}\nend", "m", color_host, f0).text.not_nil!.strip.should eq "true true true"

    prog_host = DeclHost.new(map, DefMap::PROGRAM, f0, node_loader: loader)
    expand_snippet("macro m\n{{@type}}\nend", "m", prog_host, f0).text.not_nil!.strip.should eq "main"

    # 6. resolve_path: shadowing constant overrides outer type, qualified path reaches outer type,
    #    constants resolve, and nilable/pointer suffixes fail closed when Nil/Pointer are absent.
    inner_host = DeclHost.new(map, inner, f0, node_loader: loader)
    path_res = expand_snippet(<<-CR, "inspect_paths", inner_host, f0)
      macro inspect_paths
        shadow={{Shadow}}
        outer_type={{Outer::Shadow.name}}
        local_c={{LOCAL}}
        qual_c={{Child::VAL}}
        top_c={{::TOP_CONST}}
      end
      CR
    path_res.ok?.should be_true, path_res.failure.try(&.message)
    pout = path_res.text.not_nil!
    pout.should contain("shadow=99")
    pout.should contain("outer_type=Outer::Shadow")
    pout.should contain(%(local_c="inside"))
    pout.should contain("qual_c=42")
    pout.should contain("top_c=7")
    inner_host.resolve_path("Child?").should be_nil
    inner_host.resolve_path("Child*").should be_nil
  end

  it "fails closed for instance_vars, class_vars, and unsupported TypeNode methods" do
    f0 = FileId.new(0_u32)
    src = "class Foo\n  @x : Int32 = 1\n  @@y : Int32 = 2\nend\n"
    trees, loader = parse_and_loader({f0 => src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    foo = map.lookup_path("Foo").not_nil!

    host = DeclHost.new(map, foo, f0, node_loader: loader)
    expand_snippet("macro m; {{@type.instance_vars}}; end", "m", host, f0).ok?.should be_false
    expand_snippet("macro m; {{@type.class_vars}}; end", "m", host, f0).ok?.should be_false
    expand_snippet("macro m; {{@type.totally_unsupported}}; end", "m", host, f0).ok?.should be_false
  end

  it "reflects declarations in program order as items are added incrementally" do
    f0 = FileId.new(0_u32)
    src = <<-CR
      class Base
        def bar
          1
        end
      end
      class Sub < Base
      end
      CR
    trees, loader = parse_and_loader({f0 => src})
    item_tree = Items::Lower.lower(trees[f0])
    base_item = item_tree.items[0]
    bar_item = base_item.children[0]
    sub_item = item_tree.items[1]

    map = DefMap.new
    base_id = map.declare_namespace(f0, base_item)

    # Before adding `def bar` and `class Sub < Base`:
    host_before = DeclHost.new(map, base_id, f0, node_loader: loader)
    res_before = expand_snippet(
      "macro m\nhas={{@type.has_method?(:bar)}} subs={{@type.subclasses.size}}\nend",
      "m",
      host_before,
      f0,
    )
    res_before.ok?.should be_true
    res_before.text.not_nil!.strip.should eq "has=false subs=0"

    # After adding `def bar` and `class Sub < Base`:
    map.add_member(base_id, f0, bar_item)
    map.declare_namespace(f0, sub_item)

    host_after = DeclHost.new(map, base_id, f0, node_loader: loader)
    res_after = expand_snippet(
      "macro m\nhas={{@type.has_method?(:bar)}} subs={{@type.subclasses.size}}\nend",
      "m",
      host_after,
      f0,
    )
    res_after.ok?.should be_true
    res_after.text.not_nil!.strip.should eq "has=true subs=1"
  end

  it "validates recorded HostReads and invalidates when methods, constants, subclasses, paths, flags, or version change" do
    f0 = FileId.new(0_u32)
    src = <<-CR
      class Base
        A = 1
        def foo; end
        def bar; end
        B = 2
      end
      class Sub < Base
      end
      class Later
      end
      CR
    trees, loader = parse_and_loader({f0 => src})
    item_tree = Items::Lower.lower(trees[f0])
    base_item = item_tree.items[0]
    const_a = base_item.children[0]
    def_foo = base_item.children[1]
    def_bar = base_item.children[2]
    const_b = base_item.children[3]
    sub_item = item_tree.items[1]
    later_item = item_tree.items[2]

    flags = Set{"linux"}
    ver = "1.22.2"

    # Build initial partial DefMap with only Base, A, and foo.
    map = DefMap.new(flags)
    base_id = map.declare_namespace(f0, base_item)
    map.add_member(base_id, f0, const_a)
    map.add_member(base_id, f0, def_foo)

    # 1. Method read invalidation
    h_method = DeclHost.new(map, base_id, f0, flags: flags, crystal_version: ver, node_loader: loader)
    expand_snippet("macro m; {{@type.has_method?(:bar)}}; end", "m", h_method, f0).ok?.should be_true
    DeclHost.validate_reads?(h_method.reads, map, flags, ver, loader).should be_true

    # 2. Constant read invalidation
    h_const = DeclHost.new(map, base_id, f0, flags: flags, crystal_version: ver, node_loader: loader)
    expand_snippet("macro m; {{@type.constants.size}} {{@type.constant(:B)}}; end", "m", h_const, f0).ok?.should be_true
    DeclHost.validate_reads?(h_const.reads, map, flags, ver, loader).should be_true

    # 3. Subclass read invalidation
    h_sub = DeclHost.new(map, base_id, f0, flags: flags, crystal_version: ver, node_loader: loader)
    expand_snippet("macro m; {{@type.subclasses.size}}; end", "m", h_sub, f0).ok?.should be_true
    DeclHost.validate_reads?(h_sub.reads, map, flags, ver, loader).should be_true

    # 4. Path read invalidation (missing path -> later declared)
    h_path = DeclHost.new(map, base_id, f0, flags: flags, crystal_version: ver, node_loader: loader)
    h_path.resolve_path("Later").should be_nil
    DeclHost.validate_reads?(h_path.reads, map, flags, ver, loader).should be_true

    # 5. Flag & version read invalidation
    h_env = DeclHost.new(map, base_id, f0, flags: flags, crystal_version: ver, node_loader: loader)
    expand_snippet("macro m; {{flag?(:linux)}} {{Crystal::VERSION}}; end", "m", h_env, f0).ok?.should be_true
    DeclHost.validate_reads?(h_env.reads, map, flags, ver, loader).should be_true
    DeclHost.validate_reads?(h_env.reads, map, Set{"darwin"}, ver, loader).should be_false
    DeclHost.validate_reads?(h_env.reads, map, flags, "1.23.0", loader).should be_false

    # Mutate DefMap incrementally and verify only affected reads invalidate!
    map.add_member(base_id, f0, def_bar)
    DeclHost.validate_reads?(h_method.reads, map, flags, ver, loader).should be_false
    DeclHost.validate_reads?(h_const.reads, map, flags, ver, loader).should be_true
    DeclHost.validate_reads?(h_sub.reads, map, flags, ver, loader).should be_true

    map.add_member(base_id, f0, const_b)
    DeclHost.validate_reads?(h_const.reads, map, flags, ver, loader).should be_false
    DeclHost.validate_reads?(h_sub.reads, map, flags, ver, loader).should be_true

    map.declare_namespace(f0, sub_item)
    DeclHost.validate_reads?(h_sub.reads, map, flags, ver, loader).should be_false
    DeclHost.validate_reads?(h_path.reads, map, flags, ver, loader).should be_true

    map.declare_namespace(f0, later_item)
    DeclHost.validate_reads?(h_path.reads, map, flags, ver, loader).should be_false

    # 6. Annotation read invalidation when a reopened type adds an annotation
    ann_src = "annotation Tag; end\n@[Tag]\nclass Base\nend\n"
    ann_trees, ann_loader = parse_and_loader({f0 => ann_src})
    ann_tree = Items::Lower.lower(ann_trees[f0])
    tag_item = ann_tree.items[0]
    reopen_base = ann_tree.items[1]
    map.declare_namespace(f0, tag_item)

    h_ann = DeclHost.new(map, base_id, f0, flags: flags, crystal_version: ver, node_loader: ann_loader)
    expand_snippet("macro m\n{{@type.annotation(Tag)}}\nend", "m", h_ann, f0).ok?.should be_true
    DeclHost.validate_reads?(h_ann.reads, map, flags, ver, ann_loader).should be_true

    map.declare_namespace(f0, reopen_base)
    DeclHost.validate_reads?(h_ann.reads, map, flags, ver, ann_loader).should be_false
  end

  it "reflects the last extended module first, including same-name methods" do
    file = FileId.new(0_u32)
    src = <<-CR
      module A
        def from_a; end
        def shared; 1; end
      end
      module B
        def from_b; end
        def shared; 2; end
      end
      class C
        extend A
        extend B
        def self.own; end
      end
      CR
    trees, loader = parse_and_loader({file => src})
    map = DefMap.new
    map.add_file(file, Items::Lower.lower(trees[file]))
    id = map.lookup_path("C").not_nil!
    host = DeclHost.new(map, id, file, node_loader: loader)
    res = expand_snippet("macro m\n{{@type.class.all_methods.map(&.name).join(\",\")}}\nend", "m", host, file)
    res.ok?.should be_true, res.failure.try(&.message)
    res.text.not_nil!.strip.should eq %("own,from_b,shared,from_a,shared")
    named = DeclTypeRef.member_sites(map, id, true, "shared", method: true)
    named.map { |site| loader.call(site).not_nil!.text }.should eq ["def shared; 2; end", "def shared; 1; end"]
  end

  it "matches Crystal 1.22.2 method and constant reflection" do
    f0 = FileId.new(0_u32)
    src = <<-CR
      module M1
        def from_m1; end
      end

      module M
        include M1
        def from_m; end
        def self.only_class; end
        macro mod_macro; end
      end

      class Base
        extend M
        def self.base_cls; end
        BASE_CONST = 1
        class Nested; end
      end

      class C < Base
        extend M
        def self.own; end
        def inst; end
        macro marker; end
        LOCAL = 2
        class LocalType; end
      end

      class D < Base
      end

      class E
        include M
      end
      CR
    trees, loader = parse_and_loader({f0 => src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    c = map.lookup_path("C").not_nil!
    base = map.lookup_path("Base").not_nil!
    d = map.lookup_path("D").not_nil!
    e = map.lookup_path("E").not_nil!

    host = DeclHost.new(map, c, f0, node_loader: loader)
    res = expand_snippet(<<-CR, "reflect_c", host, f0)
      macro reflect_c
        inst_methods={{@type.methods.map(&.name).join(",")}}
        inst_all={{@type.all_methods.map(&.name).join(",")}}
        has_inst={{@type.has_method?(:inst)}}
        has_marker={{@type.has_method?(:marker)}}
        cls_methods={{@type.class.methods.map(&.name).join(",")}}
        cls_all={{@type.class.all_methods.map(&.name).join(",")}}
        has_from_m={{@type.class.has_method?(:from_m)}}
        has_from_m1={{@type.class.has_method?(:from_m1)}}
        has_only_class={{@type.class.has_method?(:only_class)}}
        has_base_cls={{@type.class.has_method?(:base_cls)}}
        has_own={{@type.class.has_method?(:own)}}
        cls_has_marker={{@type.class.has_method?(:marker)}}
        has_base_const={{@type.has_constant?(:BASE_CONST)}}
        has_local={{@type.has_constant?(:LOCAL)}}
        has_local_type={{@type.has_constant?(:LocalType)}}
        has_nested={{@type.has_constant?(:Nested)}}
      end
      CR
    res.ok?.should be_true, res.failure.try(&.message)
    out = res.text.not_nil!
    out.should contain %(inst_methods="inst")
    out.should contain %(inst_all="inst")
    out.should contain "has_inst=true"
    out.should contain "has_marker=false"
    # `extend` contributes instance methods to the metaclass's all_methods
    # and has_method?, not to methods (Crystal 1.22.2).
    out.should contain %(cls_methods="own")
    out.should contain %(cls_all="own,from_m,from_m1,base_cls")
    out.should contain "has_from_m=true"
    out.should contain "has_from_m1=true"
    out.should contain "has_only_class=false"
    out.should contain "has_base_cls=true"
    out.should contain "has_own=true"
    out.should contain "cls_has_marker=false"
    out.should contain "has_base_const=false"
    out.should contain "has_local=true"
    out.should contain "has_local_type=true"
    out.should contain "has_nested=false"

    base_host = DeclHost.new(map, base, f0, node_loader: loader)
    base_res = expand_snippet(<<-CR, "reflect_base", base_host, f0)
      macro reflect_base
        has_base_const={{@type.has_constant?(:BASE_CONST)}}
        has_nested={{@type.has_constant?(:Nested)}}
      end
      CR
    base_res.ok?.should be_true, base_res.failure.try(&.message)
    base_res.text.not_nil!.should contain "has_base_const=true"
    base_res.text.not_nil!.should contain "has_nested=true"

    d_host = DeclHost.new(map, d, f0, node_loader: loader)
    d_res = expand_snippet(<<-CR, "reflect_d", d_host, f0)
      macro reflect_d
        cls_methods={{@type.class.methods.map(&.name).join(",")}}
        cls_all={{@type.class.all_methods.map(&.name).join(",")}}
        has_from_m={{@type.class.has_method?(:from_m)}}
        has_base_cls={{@type.class.has_method?(:base_cls)}}
      end
      CR
    d_res.ok?.should be_true, d_res.failure.try(&.message)
    d_out = d_res.text.not_nil!
    d_out.should contain %(cls_methods="")
    d_out.should contain %(cls_all="base_cls,from_m,from_m1")
    d_out.should contain "has_from_m=true"
    d_out.should contain "has_base_cls=true"

    e_host = DeclHost.new(map, e, f0, node_loader: loader)
    e_res = expand_snippet(<<-CR, "reflect_e", e_host, f0)
      macro reflect_e
        inst_methods={{@type.methods.map(&.name).join(",")}}
        inst_all={{@type.all_methods.map(&.name).join(",")}}
        has_from_m={{@type.has_method?(:from_m)}}
        cls_has_from_m={{@type.class.has_method?(:from_m)}}
        cls_all={{@type.class.all_methods.map(&.name).join(",")}}
      end
      CR
    e_res.ok?.should be_true, e_res.failure.try(&.message)
    e_out = e_res.text.not_nil!
    e_out.should contain %(inst_methods="")
    e_out.should contain %(inst_all="from_m,from_m1")
    e_out.should contain "has_from_m=true"
    e_out.should contain "cls_has_from_m=false"
    e_out.should contain %(cls_all="")
  end

  it "invalidates path and type-ref digests when a generic parameter is renamed" do
    f0 = FileId.new(0_u32)
    src = <<-CR
      class Box(T)
      end
      class Child < Box(T)
      end
      class Holder
        class Box(T)
        end
      end
      CR
    trees, loader = parse_and_loader({f0 => src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    box = map.lookup_path("Box").not_nil!
    child = map.lookup_path("Child").not_nil!
    holder = map.lookup_path("Holder").not_nil!
    nested = map.lookup_path("Holder::Box").not_nil!
    flags = Set(String).new

    path_host = DeclHost.new(map, child, f0, node_loader: loader)
    path_ref = path_host.resolve_path("Box").as(DeclTypeRef)
    path_ref.to_s.should eq "Box(T)"
    DeclHost.validate_reads?(path_host.reads, map, flags, nil, loader).should be_true

    super_host = DeclHost.new(map, child, f0, node_loader: loader)
    super_res = expand_snippet("macro m\n{{@type.superclass}}\nend", "m", super_host, f0)
    super_res.ok?.should be_true, super_res.failure.try(&.message)
    super_res.text.not_nil!.should contain "Box(T)"
    DeclHost.validate_reads?(super_host.reads, map, flags, nil, loader).should be_true

    anc_host = DeclHost.new(map, child, f0, node_loader: loader)
    anc_res = expand_snippet("macro m\n{{@type.ancestors.first}}\nend", "m", anc_host, f0)
    anc_res.ok?.should be_true, anc_res.failure.try(&.message)
    anc_res.text.not_nil!.should contain "Box(T)"
    DeclHost.validate_reads?(anc_host.reads, map, flags, nil, loader).should be_true

    const_host = DeclHost.new(map, holder, f0, node_loader: loader)
    const_res = expand_snippet("macro m\n{{@type.constant(:Box)}}\nend", "m", const_host, f0)
    const_res.ok?.should be_true, const_res.failure.try(&.message)
    const_res.text.not_nil!.should contain "Holder::Box(T)"
    DeclHost.validate_reads?(const_host.reads, map, flags, nil, loader).should be_true

    map[box].type_params[0] = "U"
    map[nested].type_params[0] = "U"
    DeclHost.validate_reads?(path_host.reads, map, flags, nil, loader).should be_false
    DeclHost.validate_reads?(super_host.reads, map, flags, nil, loader).should be_false
    DeclHost.validate_reads?(anc_host.reads, map, flags, nil, loader).should be_false
    DeclHost.validate_reads?(const_host.reads, map, flags, nil, loader).should be_false

    again = DeclHost.new(map, child, f0, node_loader: loader)
    again.resolve_path("Box").as(DeclTypeRef).to_s.should eq "Box(U)"
    DeclHost.validate_reads?(again.reads, map, flags, nil, loader).should be_true
    fresh = expand_snippet("macro m\n{{@type.superclass}} {{@type.ancestors.first}}\nend", "m", DeclHost.new(map, child, f0, node_loader: loader), f0)
    fresh.ok?.should be_true, fresh.failure.try(&.message)
    fresh.text.not_nil!.should contain "Box(U)"
    nested_text = expand_snippet("macro m\n{{@type.constant(:Box)}}\nend", "m", DeclHost.new(map, holder, f0, node_loader: loader), f0)
    nested_text.ok?.should be_true, nested_text.failure.try(&.message)
    nested_text.text.not_nil!.should contain "Holder::Box(U)"
  end
end

describe "DeclHost.reads_covered?" do
  recorded = [
    FlagRead.new("x", true).as(HostRead),
    PathRead.new("", "::Foo", 11_u64).as(HostRead),
    TypeMetaRead.new("Foo", false, "has_method?", "bar", 22_u64).as(HostRead),
  ]

  it "accepts no reads and a subset with equal answers" do
    DeclHost.reads_covered?([] of HostRead, recorded).should be_true
    DeclHost.reads_covered?([PathRead.new("", "::Foo", 11_u64).as(HostRead)], recorded).should be_true
  end

  it "rejects a new question" do
    DeclHost.reads_covered?([PathRead.new("", "::Bar", 11_u64).as(HostRead)], recorded).should be_false
    DeclHost.reads_covered?([TypeMetaRead.new("Foo", false, "has_method?", "baz", 22_u64).as(HostRead)], recorded).should be_false
    DeclHost.reads_covered?([TypeMetaRead.new("Foo", true, "has_method?", "bar", 22_u64).as(HostRead)], recorded).should be_false
  end

  it "rejects the same question with a different answer" do
    DeclHost.reads_covered?([FlagRead.new("x", false).as(HostRead)], recorded).should be_false
    DeclHost.reads_covered?([PathRead.new("", "::Foo", 12_u64).as(HostRead)], recorded).should be_false
  end
end

describe "DeclHost @top_level and nested constants" do
  it "returns nested types from constants, constant, and has_constant?" do
    src = <<-CR
      module M
        alias A = Int32
        class C
        end
        enum E
          Red = 1
        end
        struct S
        end
        VAL = 5
      end
      TOP = 7
      class Later
      end
      CR
    f0 = FileId.new(0_u32)
    trees, loader = parse_and_loader({f0 => src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    m_id = map.lookup_path("M").not_nil!
    host = DeclHost.new(map, m_id, f0, node_loader: loader)
    res = expand_snippet(<<-CR, "m", host, f0)
      macro m
        top={{@top_level}}
        here={{@type}}
        prog={{@top_level.constants.join(",")}}
        has_m={{@top_level.has_constant?(:M)}}
        has_top={{@top_level.has_constant?(:TOP)}}
        has_later={{@top_level.has_constant?(:Later)}}
        top_v={{@top_level.constant(:TOP)}}
        later={{@top_level.constant(:Later).class_name}}:{{@top_level.constant(:Later).name}}
        names={{@type.constants.join(",")}}
        has_a={{@type.has_constant?(:A)}}
        has_val={{@type.has_constant?(:VAL)}}
        has_no={{@type.has_constant?(:Missing)}}
        val={{@type.constant(:VAL)}}
        miss={{@type.constant(:Missing)}}
        a={{@type.constant(:A).class_name}}:{{@type.constant(:A).name}}
        c={{@type.constant(:C).name}}
        e={{@type.constant(:E).name}}
        s={{@type.constant(:S).name}}
        red_has={{@type.constant(:E).has_constant?(:Red)}}
        red={{@type.constant(:E).constants.join(",")}}
        red_v={{@type.constant(:E).constant(:Red)}}
      end
      CR
    res.ok?.should be_true, res.failure.try(&.message)
    MacroSpec.normalize(res.text.not_nil!).should eq(
      "top=main here=M prog=\"TOP,M,Later\" has_m=true has_top=true has_later=true top_v=7 later=\"TypeNode\":Later " \
      "names=\"VAL,A,C,E,S\" has_a=true has_val=true has_no=false val=5 miss=nil " \
      "a=\"TypeNode\":M::A c=M::C e=M::E s=M::S red_has=true red=\"Red\" red_v=1"
    )
  end

  it "validates reads and invalidates when a nested type appears" do
    src = <<-CR
      X = 1
      class Outer
        A = 2
        class Inner
        end
      end
      class Later
      end
      CR
    f0 = FileId.new(0_u32)
    trees, loader = parse_and_loader({f0 => src})
    item_tree = Items::Lower.lower(trees[f0])
    item_tree.items.map(&.name).should eq(["X", "Outer", "Later"])
    const_x = item_tree.items[0]
    outer_item = item_tree.items[1]
    later_item = item_tree.items[2]
    const_a = outer_item.children[0]
    inner_item = outer_item.children[1]
    outer_item.children.map(&.name).should eq(["A", "Inner"])

    map = DefMap.new
    map.add_member(DefMap::PROGRAM, f0, const_x)
    outer_id = map.declare_namespace(f0, outer_item)

    host = DeclHost.new(map, outer_id, f0, node_loader: loader)
    macro_src = <<-CR
      macro m
        top={{@top_level}}
        consts={{@top_level.constants.join(",")}}
        has_x={{@top_level.has_constant?(:X)}}
        has_outer={{@top_level.has_constant?(:Outer)}}
        has_inner={{@top_level.has_constant?(:Inner)}}
        has_later={{@top_level.has_constant?(:Later)}}
        x={{@top_level.constant(:X)}}
        outer={{@top_level.constant(:Outer).name}}
        inner={{@top_level.constant(:Inner)}}
        outer_consts={{@type.constants.join(",")}}
        has_a={{@type.has_constant?(:A)}}
        has_oi={{@type.has_constant?(:Inner)}}
        a={{@type.constant(:A)}}
        oi={{@type.constant(:Inner)}}
      end
      CR
    before = expand_snippet(macro_src, "m", host, f0)
    before.ok?.should be_true, before.failure.try(&.message)
    MacroSpec.normalize(before.text.not_nil!).should eq(
      "top=main consts=\"X,Outer\" has_x=true has_outer=true has_inner=false has_later=false " \
      "x=1 outer=Outer inner=nil outer_consts=\"\" has_a=false has_oi=false a=nil oi=nil"
    )
    DeclHost.validate_reads?(host.reads, map, Set(String).new, nil, loader).should be_true

    map.add_member(outer_id, f0, const_a)
    map.declare_namespace(f0, inner_item, outer_id)
    map.declare_namespace(f0, later_item)
    DeclHost.validate_reads?(host.reads, map, Set(String).new, nil, loader).should be_false

    after_host = DeclHost.new(map, outer_id, f0, node_loader: loader)
    after = expand_snippet(macro_src, "m", after_host, f0)
    after.ok?.should be_true, after.failure.try(&.message)
    MacroSpec.normalize(after.text.not_nil!).should eq(
      "top=main consts=\"X,Outer,Later\" has_x=true has_outer=true has_inner=false has_later=true " \
      "x=1 outer=Outer inner=nil outer_consts=\"A,Inner\" has_a=true has_oi=true a=2 oi=Outer::Inner"
    )
    DeclHost.validate_reads?(after_host.reads, map, Set(String).new, nil, loader).should be_true
  end
end

describe "DeclHost staged constant mutations" do
  it "stages and commits Array, Hash, NamedTuple, and Tuple mutations across hosts" do
    src = <<-CR
      class Box
        ARR = [] of Nil
        HSH = {:items => [] of Nil}
        NT = {prefix: ""}
        TUP = {1, 2}
      end
      CR
    f0 = FileId.new(0_u32)
    trees, loader = parse_and_loader({f0 => src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    box = map.lookup_path("Box").not_nil!

    h1 = DeclHost.new(map, box, f0, node_loader: loader)
    res1 = expand_snippet(<<-CR, "m1", h1, f0)
      macro m1
        {% ARR << :a %}
        {% HSH[:items] << :x %}
        {% HSH[:k] = 9 %}
        {% NT[:prefix] = "/v1" %}
        {% TUP << 3 %}
        ok
      end
      CR
    res1.ok?.should be_true, res1.failure.try(&.message)
    h1.mutated_constants?.should be_true
    # Not committed yet:
    map.constant_values.empty?.should be_true

    h1.commit_constants.should be_true
    map.constant_values.size.should eq 4

    # Subsequent host reads committed values and invalidates old pre-mutation reads:
    flags = Set(String).new
    DeclHost.validate_reads?(h1.reads, map, flags, nil, loader).should be_false

    h2 = DeclHost.new(map, box, f0, node_loader: loader)
    res2 = expand_snippet(<<-CR, "m2", h2, f0)
      macro m2
        arr={{ARR}}
        nested={{HSH[:items]}}
        k={{HSH[:k]}}
        nt={{NT[:prefix]}}
        tup={{TUP}}
      end
      CR
    res2.ok?.should be_true, res2.failure.try(&.message)
    MacroSpec.normalize(res2.text.not_nil!).should eq(
      %(arr=[:a] of Nil nested=[:x] of Nil k=9 nt="/v1" tup={1, 2, 3})
    )
    h2.mutated_constants?.should be_false
    h2.commit_constants.should be_false
    DeclHost.validate_reads?(h2.reads, map, flags, nil, loader).should be_true
  end

  it "rolls back staged mutations on discarded hosts or cyclic commits" do
    src = <<-CR
      class Box
        A = [] of Nil
        B = [] of Nil
      end
      CR
    f0 = FileId.new(0_u32)
    trees, loader = parse_and_loader({f0 => src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    box = map.lookup_path("Box").not_nil!

    # Discarded host leaves DefMap untouched:
    h_fail = DeclHost.new(map, box, f0, node_loader: loader)
    res_fail = expand_snippet("macro m\n{% A << :bad %}\n{% raise \"boom\" %}\nend", "m", h_fail, f0)
    res_fail.ok?.should be_false
    map.constant_values.empty?.should be_true

    # Cyclic mutation fails atomically without committing B either:
    h_cyc = DeclHost.new(map, box, f0, node_loader: loader)
    res_cyc = expand_snippet("macro m\n{% B << :good %}\n{% A << A %}\nok\nend", "m", h_cyc, f0)
    res_cyc.ok?.should be_true
    expect_raises(Macros::Failed, "cyclic macro value") do
      h_cyc.commit_constants
    end
    map.constant_values.empty?.should be_true
  end

  it "shares inherited constants by declaring owner and isolates redeclared subclass constants" do
    src = <<-CR
      class Base
        SHARED = [] of Nil
        OWN = [] of Nil
      end
      class Sub1 < Base
      end
      class Sub2 < Base
        OWN = [] of Nil
      end
      CR
    f0 = FileId.new(0_u32)
    trees, loader = parse_and_loader({f0 => src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    base = map.lookup_path("Base").not_nil!
    sub1 = map.lookup_path("Sub1").not_nil!
    sub2 = map.lookup_path("Sub2").not_nil!

    h1 = DeclHost.new(map, sub1, f0, node_loader: loader)
    expand_snippet("macro m\n{% SHARED << :from_sub1 %}\n{% OWN << :from_sub1 %}\nend", "m", h1, f0).ok?.should be_true
    h1.commit_constants.should be_true

    h2 = DeclHost.new(map, sub2, f0, node_loader: loader)
    res2 = expand_snippet(<<-CR, "m", h2, f0)
      macro m
        {% SHARED << :from_sub2 %}
        {% OWN << :from_sub2 %}
        shared={{SHARED}} own={{OWN}} base_own={{Base::OWN}}
      end
      CR
    res2.ok?.should be_true, res2.failure.try(&.message)
    h2.commit_constants.should be_true

    MacroSpec.normalize(res2.text.not_nil!).should eq(
      "shared=[:from_sub1, :from_sub2] of Nil own=[:from_sub2] of Nil base_own=[:from_sub1] of Nil"
    )
    map.constant_values.has_key?({base, "SHARED"}).should be_true
    map.constant_values.has_key?({sub1, "SHARED"}).should be_false
    map.constant_values.has_key?({sub2, "OWN"}).should be_true
  end

  it "records TypeNode reads on the active host even when TypeNodeV was stored by an earlier host" do
    src = <<-CR
      class Registry
        TYPES = [] of Nil
      end
      class Item
        DATA = [] of Nil
      end
      CR
    f0 = FileId.new(0_u32)
    trees, loader = parse_and_loader({f0 => src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    reg = map.lookup_path("Registry").not_nil!
    item = map.lookup_path("Item").not_nil!

    # Host 1 stores TypeNodeV(Item) inside Registry::TYPES
    h1 = DeclHost.new(map, reg, f0, node_loader: loader)
    expand_snippet("macro track\n{% TYPES << Item %}\nend", "track", h1, f0).ok?.should be_true
    h1.commit_constants.should be_true

    # Host 2 mutates Item::DATA
    h2 = DeclHost.new(map, item, f0, node_loader: loader)
    expand_snippet("macro add\n{% DATA << :col1 %}\nend", "add", h2, f0).ok?.should be_true
    h2.commit_constants.should be_true

    # Host 3 reads TYPES and invokes type.constant(:DATA); TypeMetaRead must go to h3.reads
    h1_reads_before = h1.reads.size
    h3 = DeclHost.new(map, reg, f0, node_loader: loader)
    res3 = expand_snippet(<<-CR, "dump", h3, f0)
      macro dump
        {% for t in TYPES %}{{t.name}}={{t.constant(:DATA)}}{% end %}
      end
      CR
    res3.ok?.should be_true, res3.failure.try(&.message)
    MacroSpec.normalize(res3.text.not_nil!).should eq "Item=[:col1] of Nil"
    h1.reads.size.should eq h1_reads_before
    h3.reads.any? do |r|
      r.is_a?(TypeMetaRead) && r.type_name == "Item" && r.query == "constant" && r.arg == "DATA"
    end.should be_true

    flags = Set(String).new
    DeclHost.validate_reads?(h3.reads, map, flags, nil, loader).should be_true

    # Mutating Item::DATA further invalidates h3's TypeMetaRead("constant")
    h4 = DeclHost.new(map, item, f0, node_loader: loader)
    expand_snippet("macro add\n{% DATA << :col2 %}\nend", "add", h4, f0).ok?.should be_true
    h4.commit_constants.should be_true
    DeclHost.validate_reads?(h3.reads, map, flags, nil, loader).should be_false
  end
end

# Composite type resolution (#33).
describe "DeclTypeExpr, UnionTypeRef, and instantiated DeclTypeRef" do
  composite_src = <<-CR
    class Object; end
    class Reference < Object; end
    struct Value < Object; end
    struct Struct < Value; end
    struct Nil < Value; end
    struct Pointer(T); end
    struct Union(*T); end
    struct Tuple(*T); end
    struct NamedTuple(**T); end
    struct StaticArray(T, N); end
    struct Int32 < Value; end
    struct Int64 < Value; end
    struct Bool < Value; end
    class String; end
    module Enumerable(T); end
    class Array(T)
      include Enumerable(T)
      CONST_TAG = 1
      def size; end
      def self.empty; end
    end
    class Hash(K, V); end
    class Box(T)
      alias MaybeT = T?
    end

    class Parent; end
    class Child1 < Parent; end
    class Child2 < Parent; end

    alias ValueUnion = String | Int32 | Nil
    alias IntNil = Int32 | Nil
    alias IntStr = Int32 | String
    alias StrInt = String | Int32
    alias IntStrBool = Int32 | String | Bool
    alias IntObj = Int32 | Object
    alias MyArr = Array
    alias BoundArr = Array(Int32?)
    alias Pair = Child1 | Child2
    alias RecArray = Int32? | Array(RecArray)
    alias DirectA = DirectB
    alias DirectB = DirectA
    alias SelfLoop = Int32 | SelfLoop
    alias BadAlias = MissingType | Int32

    module Ns
      class Target; end
      alias LocalPtr = Target*
    end
    CR

  it "parses, formats, compares, and fails closed across composite type expressions" do
    f0 = FileId.new(0_u32)
    trees, loader = parse_and_loader({f0 => composite_src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    host = DeclHost.new(map, DefMap::PROGRAM, f0, node_loader: loader)
    box_id = map.lookup_path("Box").not_nil!
    box_host = DeclHost.new(map, box_id, f0, node_loader: loader)

    res = expand_snippet(<<-CR, "check_types", host, f0)
      macro check_types
        nil_shorthand={{Int32?}}
        nil_name={{Int32?.name}}
        nil_str={{String?}}
        nil_union_types={{String?.union_types.map(&.name).join(",")}}
        arr_str={{Array(String)}}
        arr_name_t={{Array(String).name}}
        arr_name_f={{Array(String).name(generic_args: false)}}
        arr_tv={{Array(String).type_vars.map(&.name).join(",")}}
        arr_cls_tv={{Array(String).class.type_vars.size}}
        arr_nil={{Array(Int32?)}}
        arr_nil_tv_nil={{Array(Int32?).type_vars.first.nilable?}}
        hash_nested={{Hash(String, Array(Int32)?)}}
        union_fn={{Union(Int32, String)}}
        union_single={{Union(Int32)}}
        union_single_u={{Union(Int32).union?}}
        val_alias={{ValueUnion}}
        val_alias_u={{ValueUnion.union?}}
        val_alias_n={{ValueUnion.nilable?}}
        val_alias_m={{ValueUnion.union_types.map(&.name).join(",")}}
        my_arr={{MyArr(String)}}
        bound_arr={{BoundArr}}
        pair={{Pair}}
        pair_u={{Pair.union?}}
        ns_ptr={{Ns::LocalPtr}}
        rec_arr={{RecArray}}
        rec_arr_n={{RecArray.nilable?}}
        rec_arr_u={{RecArray.union?}}
        wrapped_rec={{Array(RecArray)}}
        wrapped_rec_tv={{Array(RecArray).type_vars.first}}
        wrapped_rec_tv_n={{Array(RecArray).type_vars.first.nilable?}}
        wrapped_rec_tv_u={{Array(RecArray).type_vars.first.union?}}
        nilable_nil={{Nil.nilable?}}
        nilable_val={{Value.nilable?}}
        nilable_obj={{Object.nilable?}}
        nilable_i32={{Int32.nilable?}}
        nilable_obj_u={{IntObj.nilable?}}
        nilable_nil_cls={{Nil.class.nilable?}}
        nilable_arr={{Array(String).nilable?}}
        non_union_ut={{Int32.union_types.map(&.name).join(",")}}
        union_preds={{ValueUnion.class?}},{{ValueUnion.struct?}},{{ValueUnion.module?}},{{ValueUnion.enum?}},{{ValueUnion.abstract?}},{{ValueUnion.private?}},{{ValueUnion.generic?}}
        arr_has_size={{Array(String).has_method?(:size)}}
        arr_cls_has_empty={{Array(String).class.has_method?(:empty)}}
        arr_has_const={{Array(String).has_constant?(:CONST_TAG)}}
        arr_const={{Array(String).constant(:CONST_TAG)}}
        arr_is_class={{Array(String).class?}}
        arr_is_gen={{Array(String).generic?}}
      end
      CR
    res.ok?.should be_true, res.failure.try(&.message)
    txt = res.text.not_nil!
    txt.should contain("nil_shorthand=(Int32 | Nil)")
    txt.should contain("nil_name=(Int32 | Nil)")
    txt.should contain("nil_str=(String | Nil)")
    txt.should contain(%(nil_union_types="String,Nil"))
    txt.should contain("arr_str=Array(String)")
    txt.should contain("arr_name_t=Array(String)")
    txt.should contain("arr_name_f=Array")
    txt.should contain(%(arr_tv="String"))
    txt.should contain("arr_cls_tv=0")
    txt.should contain("arr_nil=Array(Int32 | Nil)")
    txt.should contain("arr_nil_tv_nil=true")
    txt.should contain("hash_nested=Hash(String, Array(Int32) | Nil)")
    txt.should contain("union_fn=(Int32 | String)")
    txt.should contain("union_single=Int32")
    txt.should contain("union_single_u=false")
    txt.should contain("val_alias=(Int32 | String | Nil)")
    txt.should contain("val_alias_u=true")
    txt.should contain("val_alias_n=true")
    txt.should contain(%(val_alias_m="Int32,String,Nil"))
    txt.should contain("my_arr=Array(String)")
    txt.should contain("bound_arr=Array(Int32 | Nil)")
    txt.should contain("pair=(Child1 | Child2)")
    txt.should contain("pair_u=true")
    txt.should contain("ns_ptr=Pointer(Ns::Target)")
    txt.should contain("rec_arr=(Array(RecArray) | Int32 | Nil)")
    txt.should contain("rec_arr_n=true")
    txt.should contain("rec_arr_u=true")
    txt.should contain("wrapped_rec=Array(RecArray)")
    txt.should contain("wrapped_rec_tv=RecArray")
    txt.should contain("wrapped_rec_tv_n=true")
    txt.should contain("wrapped_rec_tv_u=false")
    txt.should contain("nilable_nil=true")
    txt.should contain("nilable_val=true")
    txt.should contain("nilable_obj=true")
    txt.should contain("nilable_i32=false")
    txt.should contain("nilable_obj_u=true")
    txt.should contain("nilable_nil_cls=false")
    txt.should contain("nilable_arr=false")
    txt.should contain(%(non_union_ut="Int32"))
    txt.should contain("union_preds=false,false,false,false,false,false,false")
    txt.should contain("arr_has_size=true")
    txt.should contain("arr_cls_has_empty=true")
    txt.should contain("arr_has_const=true")
    txt.should contain("arr_const=1")
    txt.should contain("arr_is_class=true")
    txt.should contain("arr_is_gen=true")

    # Pointer, nilable-pointer, and metaclass-of-union syntax via TypeDeclaration `.type.resolve`
    decl_macro = <<-CR
      macro res_decl(d)
        {% r = d.type.resolve %}
        str={{r}}
        u={{r.union?}}
        n={{r.nilable?}}
        inst={{r.instance}}
      end
      CR
    expand_snippet(decl_macro, "res_decl(x : Int32*)", host, f0).text.not_nil!.should contain("str=Pointer(Int32)")
    expand_snippet(decl_macro, "res_decl(x : Int32**)", host, f0).text.not_nil!.should contain("str=Pointer(Pointer(Int32))")
    expand_snippet(decl_macro, "res_decl(x : Int32*?)", host, f0).text.not_nil!.should contain("str=(Pointer(Int32) | Nil)")
    expand_snippet(decl_macro, "res_decl(x : Int32?*)", host, f0).text.not_nil!.should contain("str=Pointer(Int32 | Nil)")
    expand_snippet(decl_macro, "res_decl(x : (Int32 | String)?)", host, f0).text.not_nil!.should contain("str=(Int32 | String | Nil)")
    um_txt = expand_snippet(decl_macro, "res_decl(x : (Int32 | String).class)", host, f0).text.not_nil!
    um_txt.should contain("str=(Int32 | String).class")
    um_txt.should contain("u=false")
    um_txt.should contain("n=false")
    um_txt.should contain("inst=(Int32 | String)")

    # Direct host.resolve_path checks on the remaining expressions
    host.resolve_path("Int32*").not_nil!.to_s.should eq "Pointer(Int32)"
    host.resolve_path("Int32**").not_nil!.to_s.should eq "Pointer(Pointer(Int32))"
    host.resolve_path("Int32*?").not_nil!.to_s.should eq "(Pointer(Int32) | Nil)"
    host.resolve_path("Int32?*").not_nil!.to_s.should eq "Pointer(Int32 | Nil)"
    host.resolve_path("(Int32 | String)?").not_nil!.to_s.should eq "(Int32 | String | Nil)"
    host.resolve_path("(Int32 | String).class").not_nil!.to_s.should eq "(Int32 | String).class"

    # Inside Box(T): unbound type param + nilable param + Box == Box(T)
    box_res = expand_snippet(<<-CR, "check_box", box_host, f0)
      macro check_box
        t_u={{T.union?}}
        t_n={{T.nilable?}}
        t_ut={{T.union_types.map(&.name).join(",")}}
        box_eq={{Box == Box(T)}}
        box_sub={{Box(Int32) < Box(T)}}
        box_sup={{Box(T) > Box(Int32)}}
        maybe={{Box::MaybeT}}
        maybe_u={{Box::MaybeT.union?}}
        maybe_n={{Box::MaybeT.nilable?}}
      end
      CR
    box_res.ok?.should be_true, box_res.failure.try(&.message)
    btxt = box_res.text.not_nil!
    btxt.should contain("t_u=false")
    btxt.should contain("t_n=false")
    btxt.should contain(%(t_ut="T"))
    btxt.should contain("box_eq=true")
    btxt.should contain("box_sub=true")
    btxt.should contain("box_sup=true")
    btxt.should contain("maybe=(T | Nil)")
    btxt.should contain("maybe_u=true")
    btxt.should contain("maybe_n=true")

    # Fail-closed syntax and unresolvable / cyclic cases
    [
      "Array(Int32, String)",
      "Int32(String)",
      "StaticArray(Int32, 8)",
      "Tuple(Int32, String)",
      "Tuple(Int32)",
      "NamedTuple(a: Int32)",
      "Int32 -> String",
      "{Int32, String}",
      "DirectA",
      "Array(DirectA)",
      "SelfLoop",
      "Array(SelfLoop)",
      "BadAlias",
      "Missing?",
      "Array(Missing)",
      "Int32 | Missing",
      "T.class",
      "Array(String) extra",
    ].each do |bad|
      host.resolve_path(bad).should be_nil, "expected nil for #{bad}"
    end

    # Fail-closed methods on instantiated generics and unions
    expand_snippet("macro m; {{Array(String).superclass}}; end", "m", host, f0).ok?.should be_false
    expand_snippet("macro m; {{Array(String).ancestors}}; end", "m", host, f0).ok?.should be_false
    expand_snippet("macro m; {{Array(String).subclasses}}; end", "m", host, f0).ok?.should be_false
    expand_snippet("macro m; {{IntStr.superclass}}; end", "m", host, f0).ok?.should be_false
    expand_snippet("macro m; {{IntStr.ancestors}}; end", "m", host, f0).ok?.should be_false
  end

  it "matches Crystal subtype comparisons (<, <=, >, >=) across generics and unions" do
    f0 = FileId.new(0_u32)
    trees, loader = parse_and_loader({f0 => composite_src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    host = DeclHost.new(map, DefMap::PROGRAM, f0, node_loader: loader)

    res = expand_snippet(<<-CR, "check_sub", host, f0)
      macro check_sub
        a1={{Array(String) < Array}}
        a2={{Array(String) <= Array}}
        a3={{Array < Array(String)}}
        a4={{Array > Array(String)}}
        a5={{Array(String) < Enumerable}}
        a6={{Array(String) < Object}}
        a7={{Array(String) < Array(Int32)}}
        a8={{String < Array(String)}}
        a9={{Box(Int32) < Box}}
        a10={{Box > Box(Int32)}}
        u1={{Int32 < IntNil}}
        u2={{IntNil < Value}}
        u3={{IntNil > Int32}}
        u4={{Pair < Parent}}
        u5={{IntStr < IntStrBool}}
        u6={{IntStr <= StrInt}}
        u7={{IntStr < StrInt}}
      end
      CR
    res.ok?.should be_true, res.failure.try(&.message)
    txt = res.text.not_nil!
    txt.should contain("a1=true")
    txt.should contain("a2=true")
    txt.should contain("a3=false")
    txt.should contain("a4=true")
    txt.should contain("a5=true")
    txt.should contain("a6=true")
    txt.should contain("a7=false")
    txt.should contain("a8=false")
    txt.should contain("a9=true")
    txt.should contain("a10=true")
    txt.should contain("u1=true")
    txt.should contain("u2=true")
    txt.should contain("u3=true")
    txt.should contain("u4=true")
    txt.should contain("u5=true")
    txt.should contain("u6=true")
    txt.should contain("u7=false")

    # Cross-type instantiated generic comparison fails closed
    expand_snippet("macro m; {{Array(String) < Enumerable(String)}}; end", "m", host, f0).ok?.should be_false
  end

  it "validates HostReads cleanly and invalidates on alias edits or late Nil declaration" do
    f0 = FileId.new(0_u32)
    base_src = <<-CR
      class Object; end
      struct Value < Object; end
      struct Int32; end
      class String; end
      module Enumerable(T); end
      class Array(T)
        include Enumerable(T)
      end
      alias V = Int32 | String
      alias Rec = Int32? | Array(Rec)
      CR
    nil_src = "struct Nil < Value; end\n"

    trees, loader = parse_and_loader({f0 => base_src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    flags = Set(String).new

    # 1. No spurious misses on instantiated generics or unions
    h1 = DeclHost.new(map, DefMap::PROGRAM, f0, node_loader: loader)
    r1 = expand_snippet(<<-CR, "m1", h1, f0)
      macro m1
        {{Array(String).name}}
        {{Array(String).name(generic_args: false)}}
        {{Array(String).type_vars.first.name}}
        {{Array(String) < Array}}
        {{Array(String) < Enumerable}}
        {{V.union?}}
        {{V.union_types.size}}
        {{V.nilable?}}
      end
      CR
    r1.ok?.should be_true, r1.failure.try(&.message)
    DeclHost.validate_reads?(h1.reads, map, flags, nil, loader).should be_true

    # 2. Recording nilable? on Value before Nil exists, then adding Nil invalidates
    h2 = DeclHost.new(map, DefMap::PROGRAM, f0, node_loader: loader)
    r2 = expand_snippet("macro m2\n{{Value.nilable?}}\nend", "m2", h2, f0)
    r2.ok?.should be_true
    r2.text.not_nil!.strip.should eq "false"
    DeclHost.validate_reads?(h2.reads, map, flags, nil, loader).should be_true

    f1 = FileId.new(1_u32)
    nil_tree = Items::Lower.lower(Syntax::Parser.new.parse(nil_src))
    map.add_file(f1, nil_tree)
    DeclHost.validate_reads?(h2.reads, map, flags, nil, loader).should be_false

    # 3. Editing alias target invalidates PathRead (both regular and recursive alias)
    h3 = DeclHost.new(map, DefMap::PROGRAM, f0, node_loader: loader)
    h3.resolve_path("V").should_not be_nil
    h4 = DeclHost.new(map, DefMap::PROGRAM, f0, node_loader: loader)
    h4.resolve_path("Array(Rec)").should_not be_nil
    DeclHost.validate_reads?(h3.reads, map, flags, nil, loader).should be_true
    DeclHost.validate_reads?(h4.reads, map, flags, nil, loader).should be_true

    v_id = DeclHost.type_id_by_full_name(map, "V").not_nil!
    v_site = map[v_id].sites[0]
    edited_item = Items::Item.new(v_site.item.kind, v_site.item.name, v_site.item.range, v_site.item.name_range, detail: "Int32 | Object")
    map[v_id].sites[0] = Site.new(v_site.file, edited_item)
    DeclHost.validate_reads?(h3.reads, map, flags, nil, loader).should be_false

    rec_id = DeclHost.type_id_by_full_name(map, "Rec").not_nil!
    rec_site = map[rec_id].sites[0]
    edited_rec = Items::Item.new(rec_site.item.kind, rec_site.item.name, rec_site.item.range, rec_site.item.name_range, detail: "Int32 | Array(Rec)")
    map[rec_id].sites[0] = Site.new(rec_site.file, edited_rec)
    DeclHost.validate_reads?(h4.reads, map, flags, nil, loader).should be_false
  end

  it "tracks HostReads on the active host when UnionTypeRef is stored in a constant" do
    src = <<-CR
      class Object; end
      struct Value < Object; end
      struct Nil < Value; end
      struct Int32 < Value; end
      alias IntObj = Int32 | Object
      class Registry
        TYPES = [] of Nil
      end
      CR
    f0 = FileId.new(0_u32)
    trees, loader = parse_and_loader({f0 => src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    reg = map.lookup_path("Registry").not_nil!

    h1 = DeclHost.new(map, reg, f0, node_loader: loader)
    r1 = expand_snippet("macro track\n{% TYPES << IntObj %}\nend", "track", h1, f0)
    r1.ok?.should be_true, r1.failure.try(&.message)
    h1.commit_constants.should be_true

    h2 = DeclHost.new(map, reg, f0, node_loader: loader)
    r2 = expand_snippet("macro check\n{{TYPES[0].nilable?}}\nend", "check", h2, f0)
    r2.ok?.should be_true, r2.failure.try(&.message)
    r2.text.not_nil!.strip.should eq "true"
    h2.reads.any? do |r|
      r.is_a?(TypeMetaRead) && r.type_name == "Object" && r.query == "nilable?"
    end.should be_true
  end

  it "resolves only single non-metaclass named types in DeclHost.resolve_type" do
    src = <<-CR
      class Object; end
      struct Value < Object; end
      struct Nil < Value; end
      struct Int32 < Value; end
      struct Pointer(T) < Value; end
      class Box(T); end
      module Variadic(*T); end
      class Outer
        class Inner; end
      end
      alias BoxAlias = Box
      alias MaybeInt = Int32?
      alias IntOrObj = Int32 | Object
      alias IntClass = Int32.class
      CR
    f0 = FileId.new(0_u32)
    trees, _ = parse_and_loader({f0 => src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))

    int32 = map.lookup_path("Int32").not_nil!
    box = map.lookup_path("Box").not_nil!
    variadic = map.lookup_path("Variadic").not_nil!
    inner = map.lookup_path("Outer::Inner").not_nil!

    DeclHost.resolve_type(map, "Int32", DefMap::PROGRAM).should eq int32
    DeclHost.resolve_type(map, "::Int32", DefMap::PROGRAM).should eq int32
    DeclHost.resolve_type(map, "Outer::Inner", DefMap::PROGRAM).should eq inner
    DeclHost.resolve_type(map, "Box(Int32)", DefMap::PROGRAM).should eq box
    DeclHost.resolve_type(map, "BoxAlias", DefMap::PROGRAM).should eq box
    DeclHost.resolve_type(map, "Variadic(Int32, Object)", DefMap::PROGRAM).should eq variadic
    DeclHost.resolve_type(map, "Box(4)", DefMap::PROGRAM).should eq box

    DeclHost.resolve_type(map, "Int32?", DefMap::PROGRAM).should be_nil
    DeclHost.resolve_type(map, "Int32*", DefMap::PROGRAM).should be_nil
    DeclHost.resolve_type(map, "Int32.class", DefMap::PROGRAM).should be_nil
    DeclHost.resolve_type(map, "Int32 | Object", DefMap::PROGRAM).should be_nil
    DeclHost.resolve_type(map, "{Int32, Object}", DefMap::PROGRAM).should be_nil
    DeclHost.resolve_type(map, "Int32 -> Object", DefMap::PROGRAM).should be_nil
    DeclHost.resolve_type(map, "Int32[4]", DefMap::PROGRAM).should be_nil
    DeclHost.resolve_type(map, "MaybeInt", DefMap::PROGRAM).should be_nil
    DeclHost.resolve_type(map, "IntOrObj", DefMap::PROGRAM).should be_nil
    DeclHost.resolve_type(map, "IntClass", DefMap::PROGRAM).should be_nil
  end

  it "reuses Syntax::AnnotationCache across DeclTypeRef queries and read validation" do
    src = <<-CR
      annotation Tag; end
      @[Tag(label: "primary")]
      class Model
      end
      CR
    f0 = FileId.new(0_u32)
    trees, loader = parse_and_loader({f0 => src})
    map = DefMap.new
    map.add_file(f0, Items::Lower.lower(trees[f0]))
    model = map.lookup_path("Model").not_nil!

    Syntax::AnnotationCache.clear
    parses_before = Syntax::AnnotationCache.parse_count
    host = DeclHost.new(map, model, f0, node_loader: loader)
    res = expand_snippet("macro m\n{{@type.annotation(Tag)[:label]}}\nend", "m", host, f0)
    res.ok?.should be_true, res.failure.try(&.message)
    res.text.not_nil!.strip.should eq %("primary")
    after_expand = Syntax::AnnotationCache.parse_count
    after_expand.should eq parses_before + 1

    # Validating recorded reads must reuse the cached annotation parse.
    DeclHost.validate_reads?(host.reads, map, Set(String).new, nil, loader).should be_true
    Syntax::AnnotationCache.parse_count.should eq after_expand
  end

  it "preserves constant declaration file and line metadata for container and scalar constants" do
    # #56: __FILE__/__DIR__/__LINE__ in constants resolve at the constant's declaring site,
    # not ("", 1) or the macro call site's location.
    f_defs = FileId.new(0_u32)
    f_call = FileId.new(1_u32)
    defs_src = <<-CR
      # line 1
      class Config
        PATHS = [__DIR__, __FILE__]
        META = {file: __FILE__, line: __LINE__}
        SINGLE_DIR = __DIR__
        SINGLE_LINE = __LINE__
      end
      CR
    trees, loader = parse_and_loader({f_defs => defs_src})
    map = DefMap.new
    map.add_file(f_defs, Items::Lower.lower(trees[f_defs]))
    cfg = map.lookup_path("Config").not_nil!

    paths = {f_defs => "/proj/src/config.cr", f_call => "/proj/src/caller.cr"}
    host = DeclHost.new(map, cfg, f_call, node_loader: loader, file_path: ->(fid : FileId) { paths[fid]? })
    res = expand_snippet(<<-CR, "inspect_loc", host, f_call)
      macro inspect_loc
        paths={{PATHS}}
        meta={{META}}
        single_dir={{SINGLE_DIR}}
        single_line={{SINGLE_LINE}}
        via_type={{@type.constant(:PATHS)}}
      end
      CR
    res.ok?.should be_true, res.failure.try(&.message)
    out = res.text.not_nil!
    out.should contain(%(paths=["/proj/src", "/proj/src/config.cr"]))
    out.should contain(%(meta={file: "/proj/src/config.cr", line: 4}))
    out.should contain(%(single_dir="/proj/src"))
    out.should contain(%(single_line=6))
    out.should contain(%(via_type=["/proj/src", "/proj/src/config.cr"]))
  end

  it "deduplicates repeated HostRead entries while preserving distinct reads" do
    r1 = PathRead.new("Foo", "Bar", 111_u64).as(HostRead)
    r2 = PathRead.new("Foo", "Bar", 111_u64).as(HostRead)
    r3 = TypeMetaRead.new("Foo", false, "annotation", "Ann", 222_u64).as(HostRead)
    r4 = TypeMetaRead.new("Foo", false, "annotation", "Ann", 222_u64).as(HostRead)
    r5 = FlagRead.new("linux", true).as(HostRead)

    deduped = DeclHost.dedupe_reads([r1, r2, r3, r4, r5])
    deduped.size.should eq 3
    deduped.map(&.question).should eq [r1.question, r3.question, r5.question]
  end
end
