require "../syntax"
require "./item"

module ClearLS::Items
  # Lowers a file's CST into an `ItemTree`.
  #
  # Handles:
  # - declarations nested in `visibility_modifier`, annotations, doc comments;
  # - `{% if/unless/elsif/else %}` blocks: their opaque `macro_content` is
  #   reparsed with included ranges and lowered with the guarding condition;
  # - declarations recovered inside `ERROR` nodes (the grammar turns e.g.
  #   `module M` into `ERROR (constant) ...` around half-typed code);
  # - known declarative macros: getter/setter/property families, record,
  #   class_getter & co.
  class Lower
    ACCESSORS = {
      "getter"          => {getter: true, setter: false, suffix: ""},
      "getter?"         => {getter: true, setter: false, suffix: "?"},
      "getter!"         => {getter: true, setter: false, suffix: "!"},
      "setter"          => {getter: false, setter: true, suffix: ""},
      "property"        => {getter: true, setter: true, suffix: ""},
      "property?"       => {getter: true, setter: true, suffix: "?"},
      "property!"       => {getter: true, setter: true, suffix: "!"},
      "class_getter"    => {getter: true, setter: false, suffix: ""},
      "class_getter?"   => {getter: true, setter: false, suffix: "?"},
      "class_getter!"   => {getter: true, setter: false, suffix: "!"},
      "class_setter"    => {getter: false, setter: true, suffix: ""},
      "class_property"  => {getter: true, setter: true, suffix: ""},
      "class_property?" => {getter: true, setter: true, suffix: "?"},
      "class_property!" => {getter: true, setter: true, suffix: "!"},
    }

    # Kinds that open a namespace, with the item kind inside and outside `lib`.
    TYPE_DEFS = {
      Syntax::Kind::ModuleDef     => ItemKind::Module,
      Syntax::Kind::ClassDef      => ItemKind::Class,
      Syntax::Kind::StructDef     => ItemKind::Struct,
      Syntax::Kind::EnumDef       => ItemKind::Enum,
      Syntax::Kind::LibDef        => ItemKind::Lib,
      Syntax::Kind::AnnotationDef => ItemKind::Annotation,
      Syntax::Kind::CStructDef    => ItemKind::CStruct,
      Syntax::Kind::UnionDef      => ItemKind::CUnion,
    }

    ERROR_KEYWORDS = {
      "module" => ItemKind::Module, "class" => ItemKind::Class,
      "struct" => ItemKind::Struct, "enum" => ItemKind::Enum, "lib" => ItemKind::Lib,
    }

    # *owner_kind* is the namespace a fragment is being installed into.
    # `nil` is a real file (or a top-level expansion): `@x`, assigned
    # ivars, bare enum members, and `forward_missing_to` at the root are
    # dropped. A class/struct/module/enum/lib fragment keeps them, while
    # root `include` / `extend` still land in `ItemTree#mixins`.
    def self.lower(tree : Syntax::Tree, owner_kind : ItemKind? = nil, *, skip_dynamic_fallback : Bool = false) : ItemTree
      new(tree, owner_kind, skip_dynamic_fallback: skip_dynamic_fallback).run
    end

    # Lazily lowers the static fallback body of a single failed dynamic
    # `{% if %}` / `{% unless %}` / `{% begin %}` node whose fallback was
    # skipped during `lower(..., skip_dynamic_fallback: true)`.
    def self.lower_inline_fallback(
      tree : Syntax::Tree,
      node : Syntax::Node,
      owner_kind : ItemKind? = nil,
      visibility : Visibility = Visibility::Public,
      conditions : Array(Cond) = [] of Cond,
      annotations : Array(String) = [] of String,
    ) : ItemTree
      new(tree, owner_kind, skip_dynamic_fallback: false).run_inline_fallback(node, visibility, conditions, annotations)
    end

    @requires = [] of Require
    @recovered = false
    @conds = [] of Cond
    @mixins = [] of TopLevelMixin
    @macro_calls = [] of MacroCall
    @inline_macros = [] of InlineMacro
    @order_stack = [0_u32]
    @fragment_owner : ItemKind? = nil
    @skip_dynamic_fallback = false

    def initialize(@tree : Syntax::Tree, @fragment_owner : ItemKind? = nil, *, @skip_dynamic_fallback : Bool = false)
    end

    # True when *owner* is a type item, or this tree is a fragment being
    # installed into a type (`@fragment_owner`).
    private def in_type_body?(owner : Item?) : Bool
      !owner.nil? || !@fragment_owner.nil?
    end

    private def in_enum_body?(owner : Item?) : Bool
      if o = owner
        o.kind.enum?
      else
        @fragment_owner.try(&.enum?) || false
      end
    end

    def run : ItemTree
      items = [] of Item
      lower_top(@tree.root, items)
      ItemTree.new(items, @requires, @recovered, @mixins, @macro_calls, @inline_macros)
    end

    def run_inline_fallback(
      node : Syntax::Node,
      vis : Visibility,
      conditions : Array(Cond),
      annotations : Array(String),
    ) : ItemTree
      items = [] of Item
      @conds = conditions.dup
      case node.kind
      when .macro_if?, .macro_unless?
        lower_macro_if(node, items, nil, vis)
      when .macro_begin?
        node.field(Syntax::Field::Body).try { |b| lower_macro_body(b, items, nil, vis) }
      end
      unless annotations.empty?
        items.each { |it| prepend_annotations(it.annotations, annotations) }
        @macro_calls.each { |mc| prepend_annotations(mc.annotations, annotations) }
        @inline_macros.each { |im| prepend_annotations(im.annotations, annotations) }
      end
      prune_covered_expressions(items, @inline_macros)
      ItemTree.new(items, @requires, @recovered, @mixins, @macro_calls, @inline_macros)
    end

    private def next_order : UInt32
      v = @order_stack[-1]
      @order_stack[-1] = v + 1_u32
      v
    end

    private def with_child_scope(&)
      @order_stack.push(0_u32)
      yield
    ensure
      @order_stack.pop
    end

    # The file's top level. `{% skip_file %}` (compiler macro: the rest
    # of the file is not read) guards every later statement with the
    # negation of its condition: `{% skip_file if flag?(:win32) %}`,
    # `{% unless flag?(:x) %}{% skip_file %}{% end %}`. An unconditional
    # one ends the file. An unknown condition keeps the rest (as before).
    private def lower_top(root : Syntax::Node, dest : Array(Item)) : Nil
      pushed = 0
      pending_annotations = [] of String
      root.named_children.each do |node|
        if node.kind.annotation_node?
          pending_annotations << annotation_text(node)
          next
        end
        next if node.kind.comment?
        start = dest.size
        mc_start = @macro_calls.size
        im_start = @inline_macros.size
        lower_stmt(node, dest, nil, Visibility::Public)
        unless pending_annotations.empty?
          (start...dest.size).each { |idx| dest[idx].annotations.concat(pending_annotations) }
          (mc_start...@macro_calls.size).each { |idx| @macro_calls[idx].annotations.concat(pending_annotations) }
          (im_start...@inline_macros.size).each { |idx| @inline_macros[idx].annotations.concat(pending_annotations) }
          pending_annotations = [] of String
        end
        if skip = skip_file_cond(node)
          break if skip.is_a?(Bool)
          @conds.push(Cond::Not.new(skip))
          pushed += 1
        end
      end
    ensure
      pushed.try &.times { @conds.pop }
    end

    # When *node* skips the rest of the file: `true` always, else under
    # which condition. Nil when it is no `skip_file`.
    private def skip_file_cond(node : Syntax::Node) : Cond | Bool | Nil
      case node.kind
      when .macro_statement?
        expr = node.named_child(0)
        expr = expr.named_child(0) if expr && expr.kind.expressions? && expr.named_child_count == 1
        return nil unless expr
        return true if skip_file_call?(expr)
        if (expr.kind.modifier_if? || expr.kind.modifier_unless?) && (t = expr.field(Syntax::Field::Then)) && skip_file_call?(t)
          c = expr.field(Syntax::Field::Cond).try { |n| Cond.parse(n) } || Cond::Unknown.new("?")
          return expr.kind.modifier_unless? ? Cond::Not.new(c) : c
        end
      when .macro_if?, .macro_unless?
        c = node.field(Syntax::Field::Cond).try { |n| Cond.parse(n) } || Cond::Unknown.new("?")
        c = Cond::Not.new(c) if node.kind.macro_unless?
        if node.field(Syntax::Field::Then).try { |b| skips?(b) }
          return c
        end
        alt = node.field(Syntax::Field::Else)
        if alt && !alt.kind.macro_elsif? && alt.field(Syntax::Field::Body).try { |b| skips?(b) }
          return Cond::Not.new(c)
        end
      end
      nil
    end

    # A macro body holding a bare `{% skip_file %}`.
    private def skips?(body : Syntax::Node) : Bool
      body.named_children.any? { |c| c.kind.macro_statement? && skip_file_cond(c) == true }
    end

    private def skip_file_call?(node : Syntax::Node) : Bool
      (node.kind.identifier? && node.text == "skip_file") ||
        (node.kind.call? && node.field_text(Syntax::Field::Method) == "skip_file" && node.field(Syntax::Field::Receiver).nil?)
    end

    # Lowers the statements of *body* into *dest*. *owner* is the enclosing
    # item kind (nil at top level), which changes meaning of some nodes.
    #
    # Annotations left pending at the end are returned (none are lost when
    # *pending_annotations* is passed on to the next macro piece).
    private def lower_body(body : Syntax::Node, dest : Array(Item), owner : Item?,
                           pending_annotations = [] of String, vis : Visibility = Visibility::Public) : Array(String)
      lower_nodes(body.named_children, dest, owner, pending_annotations, vis: vis)
    end

    private def lower_nodes(nodes : Array(Syntax::Node), dest : Array(Item), owner : Item?,
                            pending_annotations = [] of String, vis : Visibility = Visibility::Public) : Array(String)
      macro_dest = owner ? owner.macro_calls : @macro_calls
      inline_dest = owner ? owner.inline_macros : @inline_macros
      spilled = [] of Syntax::Node
      nodes.each do |node|
        if node.kind.annotation_node?
          pending_annotations << annotation_text(node)
          next
        end
        next if node.kind.comment?
        start = dest.size
        mc_start = macro_dest.size
        im_start = inline_dest.size
        lower_stmt(node, dest, owner, vis, spilled)
        unless pending_annotations.empty?
          (start...dest.size).each { |idx| dest[idx].annotations.concat(pending_annotations) }
          (mc_start...macro_dest.size).each { |idx| macro_dest[idx].annotations.concat(pending_annotations) }
          (im_start...inline_dest.size).each { |idx| inline_dest[idx].annotations.concat(pending_annotations) }
          pending_annotations = [] of String
        end
        unless spilled.empty?
          pending_annotations = lower_nodes(spilled, dest, owner, pending_annotations, vis: Visibility::Public)
          spilled = [] of Syntax::Node
        end
      end
      prune_covered_expressions(dest, inline_dest)
      pending_annotations
    end

    private def lower_stmt(node : Syntax::Node, dest : Array(Item), owner : Item?, vis : Visibility, spilled : Array(Syntax::Node)? = nil) : Nil
      kind = node.kind
      case kind
      when .visibility_modifier?
        v = case node.field_text(Syntax::Field::Visibility)
            when "private"   then Visibility::Private
            when "protected" then Visibility::Protected
            else                  Visibility::Public
            end
        node.named_children.each do |child|
          lower_stmt(child, dest, owner, v, spilled) unless child.kind.private? || child.kind.protected?
        end
      when .module_def?, .class_def?, .struct_def?, .enum_def?, .lib_def?,
           .annotation_def?, .c_struct_def?, .union_def?
        dest << lower_type(node, TYPE_DEFS[kind], vis, owner)
      when .method_def?, .abstract_method_def?
        spill_idx = (@tree.has_error? || @recovered) ? spill_boundary(node) : nil
        d = lower_def(node, ItemKind::Def, vis, is_abstract: kind.abstract_method_def?)
        dest << d
        if in_type_body?(owner) && (sig = d.signature) && kind.method_def? && (sig.receiver.nil? || sig.receiver == "self")
          name = sig.receiver ? "self.#{d.name}" : d.name
          dest.concat(assigned_ivars(node, sig, name, d.order, limit: spill_idx))
        end
        # Crystal forbids declarations inside `def`, so one there means
        # error recovery attached following class/module statements to an
        # unterminated body: recover the entire tail in order.
        if spill_idx && (body = node.field(Syntax::Field::Body))
          tail = body.named_children[spill_idx..]
          if spilled
            spilled.concat(tail)
          else
            lower_nodes(tail, dest, owner, [] of String, vis: Visibility::Public)
          end
        end
      when .macro_def?
        dest << lower_def(node, ItemKind::Macro, vis, is_abstract: false)
      when .fun_def?
        dest << lower_def(node, ItemKind::Fun, vis, is_abstract: false)
      when .const_assign?
        if lhs = node.field(Syntax::Field::Lhs)
          dest << item(ItemKind::Constant, lhs.text, node, lhs, vis, detail: node.field_text(Syntax::Field::Rhs))
        end
      when .constant?
        # Bare constant in an enum body is a member.
        if in_enum_body?(owner)
          dest << item(ItemKind::Constant, node.text, node, node, vis)
        end
      when .alias_node?
        if name = node.field(Syntax::Field::Name)
          dest << item(ItemKind::Alias, name.text, node, name, vis, detail: node.field_text(Syntax::Field::Type))
        end
      when .type_def?
        if name = node.field(Syntax::Field::Name)
          dest << item(ItemKind::TypeDef, name.text, node, name, vis, detail: node.field_text(Syntax::Field::Type))
        end
      when .global_var?
        if name = node.field(Syntax::Field::Name)
          dest << item(ItemKind::CVar, name.text, node, name, vis, detail: node.field_text(Syntax::Field::Type))
        end
      when .c_struct_fields?, .union_fields?
        type = node.field_text(Syntax::Field::Type)
        node.fields(Syntax::Field::Name).each do |name|
          next unless name.named?
          dest << item(ItemKind::CField, name.text, node, name, vis, detail: type)
        end
      when .type_declaration?
        var = node.field(Syntax::Field::Var)
        if var && in_type_body?(owner) && (var.kind.instance_var? || var.kind.class_var?)
          k = var.kind.instance_var? ? ItemKind::InstanceVar : ItemKind::ClassVar
          dest << item(k, var.text, node, var, vis, detail: node.field_text(Syntax::Field::Type))
        end
      when .assign?
        # `@x = 1` / `@@x = 0` in a type body: an ivar/cvar with an initial
        # value (typed from the value text later).
        lhs = node.field(Syntax::Field::Lhs)
        if lhs && in_type_body?(owner) && (lhs.kind.instance_var? || lhs.kind.class_var?)
          k = lhs.kind.instance_var? ? ItemKind::InstanceVar : ItemKind::ClassVar
          dest << item(k, lhs.text, node, lhs, vis, detail: node.field_text(Syntax::Field::Rhs), initializer: true)
        end
      when .include?, .extend?
        if target = node.named_children.find { |c| !c.kind.error? && !c.kind.comment? }
          ord = next_order
          # Root includes of a fragment stay on the tree (`walk_scope`
          # installs them on the caller's namespace). Nested includes
          # belong to the type item that contains them.
          if owner
            owner.mixins << Mixin.new(target.text, kind.extend?, node.range, @conds.dup, order: ord)
          else
            @mixins << TopLevelMixin.new(target.text, kind.extend?, node.range, @conds.dup, order: ord)
          end
        end
      when .require?
        if str = node.named_child(0)
          @requires << Require.new(string_value(str), node.range, @conds.dup, order: next_order)
        end
      when .call?
        lower_call_stmt(node, dest, owner, vis)
      when .index_call?
        lower_index_call_stmt(node, owner, vis)
      when .identifier?
        lower_bare_macro_call(node, owner, vis)
      when .macro_for?
        record_inline(InlineKind::For, node, owner, vis)
      when .macro_expression?
        # A standalone `{{ ... }}` is a declaration-level expression, including
        # one inside a reparsed flag-known `{% if %}` branch (that branch is a
        # different `Syntax::Tree`, but `parse_ranges` keeps the original byte
        # offsets). A splice such as `def {{name.id}}` is the method name, or
        # a fragment a broken reparse leaves under an ERROR node; it belongs
        # to the enclosing declaration, not a second expression.
        record_inline(InlineKind::Expression, node, owner, vis) if standalone_macro_expression?(node)
      when .macro_statement?
        # Top-level `{% skip_file %}` and pure-flag `{% skip_file if flag?(:x) %}`
        # are already applied by `lower_top`. An unknown guard (`compare_versions`)
        # is recorded so it can be evaluated dynamically. Type-body `{% %}` is
        # always recorded: `skip_file` only ends a file at the top level.
        record_inline(InlineKind::Statement, node, owner, vis) unless static_top_level_skip?(node, owner)
      when .macro_if?, .macro_unless?
        # Unknown `{% if %}` is recorded before its static fallback items, so a
        # later pass can expand it and skip those items when expansion works.
        if macro_if_has_unknown?(node)
          record_inline(InlineKind::CondIf, node, owner, vis)
          lower_macro_if(node, dest, owner, vis) unless @skip_dynamic_fallback
        else
          lower_macro_if(node, dest, owner, vis)
        end
      when .macro_begin?
        if (body = node.field(Syntax::Field::Body)) && contains_dynamic_macro?(body)
          record_inline(InlineKind::Begin, node, owner, vis)
          lower_macro_body(body, dest, owner, vis) unless @skip_dynamic_fallback
        else
          node.field(Syntax::Field::Body).try { |b| lower_macro_body(b, dest, owner, vis) }
        end
      when .begin?
        # Plain `begin ... end` (also emitted by `{{ yield }}` around macro
        # block bodies). Exception-handling `begin ... rescue/ensure ... end`
        # is runtime control flow where Crystal forbids declarations.
        unless node.field(Syntax::Field::Rescue) || node.field(Syntax::Field::Else) || node.field(Syntax::Field::Ensure)
          node.field(Syntax::Field::Body).try { |b| lower_body(b, dest, owner, vis: vis) }
        end
      when .error?
        @recovered = true
        lower_error(node, dest, owner, vis)
      when .expressions?
        lower_body(node, dest, owner, vis: vis)
      end
    end

    # -- types --------------------------------------------------------------

    private def lower_type(node : Syntax::Node, kind : ItemKind, vis : Visibility, owner : Item?) : Item
      ord = next_order
      name_node = node.field(Syntax::Field::Name)
      path_text = name_node.try(&.text) || ""
      params = [] of String
      splat = nil
      if name_node && name_node.kind.generic_type?
        path_text = name_node.named_child(0).try(&.text) || ""
        name_node.field(Syntax::Field::Params).try &.named_children.each_with_index do |p, i|
          if p.kind.splat?
            splat = i
            params << (p.named_child(0).try(&.text) || "")
          else
            params << p.text
          end
        end
      end
      global = path_text.starts_with?("::")
      path = path_text.lchop("::").split("::").reject(&.empty?)
      path = ["?"] if path.empty?
      is_abstract = node.children.any? { |c| !c.named? && c.type == "abstract" }
      header = TypeHeader.new(path, global, params, splat,
        node.field_text(Syntax::Field::Superclass), is_abstract,
        kind.enum? ? node.field_text(Syntax::Field::Type) : nil)
      result = Item.new(kind, path.last, node.range, (name_node || node).range,
        visibility: vis, doc: doc_for(node), conditions: @conds.dup, header: header, order: ord)
      with_child_scope do
        if body = node.field(Syntax::Field::Body)
          lower_body(body, result.children, result)
        end
        enum_predicates(node, result) if kind.enum?
      end
      result
    end

    # The predicates the compiler defines on an enum: `red?` per member
    # (`member.underscore`), located at the member's name (where the
    # compiler reports them). `@[Flags]` adds `none?` (at the enum's name)
    # and has no `all?`.
    private def enum_predicates(node : Syntax::Node, enum_item : Item) : Nil
      flags = false
      prev = node.prev_sibling
      while prev && (prev.kind.annotation_node? || prev.kind.comment?)
        flags = true if prev.kind.annotation_node? && annotation_text(prev).strip == "Flags"
        prev = prev.prev_sibling
      end
      names = Set(String).new
      preds = [] of Item
      enum_item.children.each do |m|
        next unless m.kind.constant? && m.origin.source?
        name = m.name.underscore + "?"
        next if flags && name == "all?"
        next unless names.add?(name)
        preds << predicate(name, m.name_range, m.conditions)
      end
      preds << predicate("none?", enum_item.name_range, enum_item.conditions) if flags && names.add?("none?")
      enum_item.children.concat(preds)
    end

    private def predicate(name : String, at : TextRange, conditions : Array(Cond)) : Item
      sig = Signature.new([] of Param, "Bool", [] of String, nil, false, false, nil)
      Item.new(ItemKind::Def, name, at, at, origin: Origin::Macro, conditions: conditions.dup, signature: sig, order: next_order)
    end

    # -- defs, macros, funs --------------------------------------------------

    # `@x = v` / `@@x = v` assignments in a def body, as `Origin::Assigned`
    # ivar items of the owner (type_inference.md: the compiler types
    # undeclared ivars from these syntactic forms). Nested blocks count;
    # nested defs and type bodies don't.
    private def assigned_ivars(def_node : Syntax::Node, sig : Signature, def_name : String, order : UInt32, *, limit : Int32? = nil) : Array(Item)
      found = [] of Item
      # `def initialize(@x : T, @y = v)` / `def hook(&@hook : T ->)`: params
      # that assign ivars (any def).
      def_node.field(Syntax::Field::Params).try &.named_children.each do |p|
        next unless p.kind.param? || p.kind.block_param?
        iv = p.field(Syntax::Field::Name) || next
        next unless iv.kind.instance_var? || iv.kind.class_var?
        detail = if r = p.field_text(Syntax::Field::Type)
                   ": #{r}"
                 elsif d = p.field_text(Syntax::Field::Default)
                   "= #{d}"
                 elsif p.kind.block_param?
                   ": -> Nil"
                 else
                   "?"
                 end
        k = iv.kind.instance_var? ? ItemKind::InstanceVar : ItemKind::ClassVar
        found << Item.new(k, iv.text, p.range, iv.range, origin: Origin::Param, doc: def_name,
          conditions: @conds.dup, detail: detail, order: order)
      end
      body = def_node.field(Syntax::Field::Body) || return found
      params = {} of String => Param
      sig.params.each do |p|
        if name = p.name
          params[name] = p
          stripped = name.lchop("@@").lchop('@')
          params[stripped] = p unless stripped.empty?
        end
      end
      # Track local variables assigned in the def body so `@x = local_var`
      # records the local's declared type (if any) or `?` rather than letting
      # isolated RHS inference mistakenly resolve `local_var` to `self.local_var`.
      locals = {} of String => String?
      children = body.named_children
      walk_count = limit ? Math.min(limit, children.size) : children.size
      walk_count.times do |idx|
        children[idx].walk do |n|
          next false if n.kind.method_def? || n.kind.class_def? || n.kind.struct_def? || n.kind.module_def? ||
                        n.kind.macro_def? || n.kind.macro_content? || n.kind.proc_node?
          case n.kind
          when .type_declaration?
            if (var = n.field(Syntax::Field::Var)) && var.kind.identifier?
              locals[var.text] = n.field_text(Syntax::Field::Type)
            end
          when .assign?
            lhss = n.fields(Syntax::Field::Lhs).select(&.named?)
            rhss = n.fields(Syntax::Field::Rhs).select(&.named?)
            emit_assigned_targets(found, n.range, lhss, rhss, params, locals, Origin::Assigned, def_name, order)
            lhss.each do |lhs|
              if lhs.kind.identifier?
                locals[lhs.text] = nil unless locals.has_key?(lhs.text)
              end
            end
          when .op_assign?
            lhs = n.field(Syntax::Field::Lhs)
            rhs = n.field(Syntax::Field::Rhs)
            op = n.named_children.find(&.kind.operator?).try(&.text)
            if lhs && (lhs.kind.instance_var? || lhs.kind.class_var?) && (op == "||=" || op == "&&=")
              text = assigned_rhs_text(rhs, params, locals)
              k = lhs.kind.instance_var? ? ItemKind::InstanceVar : ItemKind::ClassVar
              found << Item.new(k, lhs.text, n.range, lhs.range, origin: Origin::OpAssigned, doc: def_name,
                conditions: @conds.dup, detail: text, order: order)
            elsif lhs && lhs.kind.identifier?
              locals[lhs.text] = nil unless locals.has_key?(lhs.text)
            end
          when .out?
            # `LibX.f(out @x)` (rule 7): assigned, but typed by compiler facts
            # only; recorded with an untypeable value.
            if (iv = n.named_child(0)) && (iv.kind.instance_var? || iv.kind.class_var?)
              k = iv.kind.instance_var? ? ItemKind::InstanceVar : ItemKind::ClassVar
              found << Item.new(k, iv.text, n.range, iv.range, origin: Origin::Assigned, doc: def_name,
                conditions: @conds.dup, detail: "?", order: order)
            end
          end
          true
        end
      end
      found
    end

    private def emit_assigned_targets(
      found : Array(Item),
      assign_range : TextRange,
      lhss : Array(Syntax::Node),
      rhss : Array(Syntax::Node),
      params : Hash(String, Param),
      locals : Hash(String, String?),
      origin : Origin,
      def_name : String,
      order : UInt32,
    ) : Nil
      return if lhss.empty?
      if lhss.size == 1
        lhs = lhss[0]
        return unless lhs.kind.instance_var? || lhs.kind.class_var?
        text = assigned_rhs_text(rhss[0]?, params, locals)
        k = lhs.kind.instance_var? ? ItemKind::InstanceVar : ItemKind::ClassVar
        found << Item.new(k, lhs.text, assign_range, lhs.range, origin: origin, doc: def_name,
          conditions: @conds.dup, detail: text, order: order)
        return
      end

      # Multi-target assignment: `@a, @b = v1, v2`, `a, @b = v1, v2`,
      # `@a, @b = {v1, v2}`, or `@a, @b = expr`.
      tuple_elems = if rhss.size == 1 && rhss[0].kind.tuple_node?
                      elems = rhss[0].named_children.reject { |c| c.kind.comment? || c.kind.operator? }
                      elems.any?(&.kind.splat?) ? nil : elems
                    end
      lhss.each_with_index do |lhs, i|
        next unless lhs.kind.instance_var? || lhs.kind.class_var?
        text = if rhss.size == lhss.size
                 assigned_rhs_text(rhss[i]?, params, locals)
               elsif elems = tuple_elems
                 assigned_rhs_text(elems[i]?, params, locals)
               elsif rhss.size == 1 && (single = rhss[0])
                 if single.kind.identifier? && locals.has_key?(single.text) && !params.has_key?(single.text)
                   "?"
                 else
                   "(#{single.text})[#{i}]"
                 end
               else
                 "?"
               end
        k = lhs.kind.instance_var? ? ItemKind::InstanceVar : ItemKind::ClassVar
        found << Item.new(k, lhs.text, assign_range, lhs.range, origin: origin, doc: def_name,
          conditions: @conds.dup, detail: text, order: order)
      end
    end

    private def assigned_rhs_text(rhs : Syntax::Node?, params : Hash(String, Param), locals : Hash(String, String?)) : String
      return "" unless rhs
      if rhs.kind.identifier?
        if p = params[rhs.text]?
          if r = p.restriction
            return ": #{r}"
          elsif d = p.default
            return "= #{d}"
          elsif p.kind.block?
            return ": -> Nil"
          else
            return "?"
          end
        end
        if locals.has_key?(rhs.text)
          return (t = locals[rhs.text]) ? ": #{t}" : "?"
        end
      end
      rhs.text
    end

    private def spill_boundary(def_node : Syntax::Node) : Int32?
      body = def_node.field(Syntax::Field::Body) || return nil
      children = body.named_children
      idx = children.index { |n| spill_trigger?(n) } || return nil
      while idx > 0 && children[idx - 1].kind.annotation_node?
        idx -= 1
      end
      idx
    end

    private def spill_trigger?(node : Syntax::Node) : Bool
      k = node.kind
      k.method_def? || k.abstract_method_def? || k.macro_def? || k.fun_def? ||
        k.visibility_modifier? ||
        k.class_def? || k.struct_def? || k.module_def? || k.enum_def? || k.lib_def? ||
        k.annotation_def? || k.c_struct_def? || k.union_def? ||
        k.const_assign? || k.alias_node? || k.type_def? || k.include? || k.extend?
    end

    private def lower_def(node : Syntax::Node, kind : ItemKind, vis : Visibility, *, is_abstract : Bool) : Item
      name_node = node.field(Syntax::Field::Name)
      receiver = node.fields(Syntax::Field::ClassNode).find(&.named?).try(&.text)
      params = [] of Param
      variadic = false
      if list = node.field(Syntax::Field::Params)
        list.children.each do |p|
          variadic = true if !p.named? && p.type == "..."
          next if !p.named? || p.trivia?
          params << lower_param(p)
        end
      end
      free_vars = node.field(Syntax::Field::Forall).try(&.named_children.map(&.text)) || [] of String
      sig = Signature.new(params, node.field_text(Syntax::Field::Type), free_vars, receiver,
        is_abstract, variadic, node.field_text(Syntax::Field::RealName))
      body_hash = 0_u64
      if kind.macro?
        body_hash = StableHash.hash(node.field(Syntax::Field::Body).try(&.text) || "")
      end
      Item.new(kind, name_node.try(&.text) || "?", node.range, (name_node || node).range,
        visibility: vis, doc: doc_for(node, ditto: true), conditions: @conds.dup, signature: sig,
        order: next_order, body_hash: body_hash)
    end

    private def lower_param(p : Syntax::Node) : Param
      kind = case p.kind
             when .splat_param?        then ParamKind::Splat
             when .double_splat_param? then ParamKind::DoubleSplat
             when .block_param?        then ParamKind::Block
             else                           ParamKind::Positional
             end
      # `fun puts(UInt8*)` has a bare type as parameter.
      if kind.positional? && !p.kind.param? && !p.kind.fun_param?
        return Param.new(kind, nil, nil, p.text, nil, p.range)
      end
      Param.new(kind, p.field_text(Syntax::Field::Name), p.field_text(Syntax::Field::ExternName),
        p.field_text(Syntax::Field::Type), p.field_text(Syntax::Field::Default), p.range)
    end

    # -- declaration-level macro calls ----------------------------------------

    private def valid_macro_call_name?(name : String) : Bool
      return true if name == "[]" || name == "[]?"
      first = name[0]? || return false
      first.letter? || first == '_'
    end

    private def constant_receiver?(recv : Syntax::Node?) : Bool
      return true if recv.nil?
      recv.kind.constant? || recv.kind.generic_instance_type?
    end

    private def lower_call_stmt(node : Syntax::Node, dest : Array(Item), owner : Item?, vis : Visibility) : Nil
      recv = node.field(Syntax::Field::Receiver)
      return unless constant_receiver?(recv)
      method_node = node.field(Syntax::Field::Method) || return
      method_name = method_node.text
      return unless valid_macro_call_name?(method_name)

      ord = next_order
      builtin = recv.nil? && lower_builtin_call(node, dest, owner, vis, ord)
      block = node.field(Syntax::Field::Block)
      pos_count, named_keys, has_splat, has_double_splat, has_block_arg = extract_call_args(node, recv, method_node, block)
      call_range = call_range_with_heredocs(node)
      call_text = call_range == node.range ? node.text : @tree.text.byte_slice(call_range.start, call_range.size)

      macro_dest = owner ? owner.macro_calls : @macro_calls
      macro_dest << MacroCall.new(
        receiver: recv.try(&.text),
        name: method_name,
        range: call_range,
        name_range: method_node.range,
        block_range: block.try(&.range),
        has_block: !block.nil? || has_block_arg,
        pos_count: pos_count,
        named_keys: named_keys,
        has_splat: has_splat,
        has_double_splat: has_double_splat,
        visibility: vis,
        doc: doc_for(node),
        annotations: [] of String,
        conditions: @conds.dup,
        text_hash: StableHash.hash(call_text),
        order: ord,
        builtin: builtin
      )
    end

    private def lower_index_call_stmt(node : Syntax::Node, owner : Item?, vis : Visibility) : Nil
      recv = node.field(Syntax::Field::Receiver) || return
      return unless recv.kind.constant? || recv.kind.generic_instance_type?
      close = node.children.reverse_each.find { |c| !c.named? && c.type.starts_with?(']') }
      name = "[]#{close.try(&.type.lchop(']'))}"
      return unless name == "[]" || name == "[]?"

      method_node = node.field(Syntax::Field::Method)
      block = node.field(Syntax::Field::Block)
      pos_count, named_keys, has_splat, has_double_splat, has_block_arg = extract_call_args(node, recv, method_node, block)
      call_range = call_range_with_heredocs(node)
      call_text = call_range == node.range ? node.text : @tree.text.byte_slice(call_range.start, call_range.size)

      macro_dest = owner ? owner.macro_calls : @macro_calls
      macro_dest << MacroCall.new(
        receiver: recv.text,
        name: name,
        range: call_range,
        name_range: (method_node || node).range,
        block_range: block.try(&.range),
        has_block: !block.nil? || has_block_arg,
        pos_count: pos_count,
        named_keys: named_keys,
        has_splat: has_splat,
        has_double_splat: has_double_splat,
        visibility: vis,
        doc: doc_for(node),
        annotations: [] of String,
        conditions: @conds.dup,
        text_hash: StableHash.hash(call_text),
        order: next_order,
        builtin: false
      )
    end

    private def call_range_with_heredocs(node : Syntax::Node) : TextRange
      return node.range unless node.text.includes?("<<-")
      max_end = node.end_byte
      node.walk do |n|
        next false if n.kind.block?
        if n.kind.heredoc_start?
          if body = Syntax.heredoc_body_for(n)
            max_end = body.end_byte if body.end_byte > max_end
          end
        end
        true
      end
      max_end > node.end_byte ? TextRange.new(node.start_byte, max_end) : node.range
    end

    private def lower_bare_macro_call(node : Syntax::Node, owner : Item?, vis : Visibility) : Nil
      name = node.text
      return unless valid_macro_call_name?(name)
      macro_dest = owner ? owner.macro_calls : @macro_calls
      macro_dest << MacroCall.new(
        receiver: nil,
        name: name,
        range: node.range,
        name_range: node.range,
        block_range: nil,
        has_block: false,
        pos_count: 0,
        named_keys: [] of String,
        has_splat: false,
        has_double_splat: false,
        visibility: vis,
        doc: doc_for(node),
        annotations: [] of String,
        conditions: @conds.dup,
        text_hash: StableHash.hash(node.text),
        order: next_order,
        builtin: false
      )
    end

    private def extract_call_args(node : Syntax::Node, recv : Syntax::Node?, method_node : Syntax::Node?,
                                  block : Syntax::Node?) : {Int32, Array(String), Bool, Bool, Bool}
      pos_count = 0
      named_keys = [] of String
      has_splat = false
      has_double_splat = false
      has_block_arg = false

      arg_nodes = if args_node = node.field(Syntax::Field::Arguments)
                    args_node.named_children
                  else
                    node.named_children.reject do |c|
                      c == recv || c == method_node || c == block || (node.kind.index_call? && c.kind.operator?)
                    end
                  end

      arg_nodes.each do |c|
        # The grammar represents `private macro_name` as a call with a
        # zero-width missing argument, but Crystal calls it with no args.
        next if c.kind.comment? || c.missing?
        if c.kind.named_expr?
          key = c.field(Syntax::Field::Name) || c.named_child(0)
          key_text = key ? (key.kind.string_node? ? string_value(key) : key.text) : ""
          named_keys << key_text
        elsif c.kind.splat?
          has_splat = true
        elsif c.kind.double_splat?
          has_double_splat = true
        elsif c.kind.block_argument?
          has_block_arg = true
        else
          pos_count += 1
        end
      end

      {pos_count, named_keys, has_splat, has_double_splat, has_block_arg}
    end

    # -- built-in accessor calls (fast path) --------------------------------

    private def lower_builtin_call(node : Syntax::Node, dest : Array(Item), owner : Item?, vis : Visibility, order : UInt32) : Bool
      return false if node.field(Syntax::Field::Receiver)
      method = node.field_text(Syntax::Field::Method) || return false
      args = node.field(Syntax::Field::Arguments).try(&.named_children) || [] of Syntax::Node
      before = dest.size

      if spec = ACCESSORS[method]?
        class_level = method.starts_with?("class_")
        args.each do |arg|
          name_node, type, default = accessor_target(arg)
          next unless name_node
          name, name_range = name_node.text, name_node.range
          name = name_node.kind.string_node? ? string_value(name_node) : name.lchop(':')
          receiver = class_level ? "self" : nil
          if spec[:getter]
            # `getter! x : T` defines `x : T` (raises on nil) and `x? : T?`.
            getters = if spec[:suffix] == "!"
                        nilable_type = type.try { |t| t.ends_with?('?') ? t : "#{t}?" }
                        [{name, type}, {name + "?", nilable_type}]
                      else
                        [{name + spec[:suffix], type}]
                      end
            getters.each do |(gname, gtype)|
              sig = Signature.new([] of Param, gtype, [] of String, receiver, false, false, nil)
              dest << Item.new(ItemKind::Def, gname, node.range, name_range,
                visibility: vis, origin: Origin::Macro, doc: doc_for(node, ditto: true), conditions: @conds.dup, signature: sig, order: order)
            end
          end
          if spec[:setter]
            param = Param.new(ParamKind::Positional, name, nil, type, nil, name_range)
            sig = Signature.new([param], nil, [] of String, receiver, false, false, nil)
            dest << Item.new(ItemKind::Def, name + "=", node.range, name_range,
              visibility: vis, origin: Origin::Macro, doc: doc_for(node, ditto: true), conditions: @conds.dup, signature: sig, order: order)
          end
          if in_type_body?(owner)
            ivar = (class_level ? "@@" : "@") + name
            ivar_detail = if spec[:suffix] == "!" && type
                            type.ends_with?('?') ? type : "#{type}?"
                          else
                            type || default
                          end
            dest << Item.new(class_level ? ItemKind::ClassVar : ItemKind::InstanceVar, ivar, node.range, name_range,
              visibility: vis, origin: Origin::Macro, conditions: @conds.dup, detail: ivar_detail,
              initializer: type.nil? && !default.nil?, order: order)
          end
        end
      elsif method == "record" && (name_node = args.first?) && name_node.kind.constant?
        lower_record(node, name_node, args[1..], dest, vis, order)
      elsif method == "forward_missing_to" && in_type_body?(owner) && args.size == 1
        # What the macro defines: `macro method_missing(call)` that
        # repeats the call on the target. `detail` is the target text
        # (`@x`, `x`, `self.x`); a hand-written `method_missing` has none.
        name_node = node.field(Syntax::Field::Method) || node
        dest << Item.new(ItemKind::Macro, "method_missing", node.range, name_node.range, visibility: vis,
          origin: Origin::Macro, doc: doc_for(node), conditions: @conds.dup, detail: args[0].text, order: order)
      end

      dest.size > before
    end

    # `getter x`, `getter x : T`, `getter x = v`, `getter x : T = v`, `getter :x`.
    private def accessor_target(arg : Syntax::Node) : {Syntax::Node?, String?, String?}
      case arg.kind
      when .identifier?, .symbol_node?, .string_node?
        {arg, nil, nil}
      when .type_declaration?
        {arg.field(Syntax::Field::Var), arg.field_text(Syntax::Field::Type), arg.field_text(Syntax::Field::Value)}
      when .assign?
        {arg.field(Syntax::Field::Lhs), nil, arg.field_text(Syntax::Field::Rhs)}
      else
        {nil, nil, nil}
      end
    end

    private def lower_record(node : Syntax::Node, name_node : Syntax::Node, fields : Array(Syntax::Node), dest : Array(Item), vis : Visibility, order : UInt32) : Nil
      header = TypeHeader.new([name_node.text], false, [] of String, nil, nil, false, nil)
      rec = Item.new(ItemKind::Struct, name_node.text, node.range, name_node.range,
        visibility: vis, origin: Origin::Macro, doc: doc_for(node), conditions: @conds.dup, header: header, order: order)
      params = [] of Param
      child_order = 1_u32
      fields.each do |f|
        name_node2, type, default = accessor_target(f)
        next unless name_node2
        name, name_range2 = name_node2.text, name_node2.range
        params << Param.new(ParamKind::Positional, name, nil, type, default, f.range)
        sig = Signature.new([] of Param, type, [] of String, nil, false, false, nil)
        rec.children << Item.new(ItemKind::Def, name, f.range, name_range2, origin: Origin::Macro, signature: sig, order: child_order)
        child_order += 1_u32
        rec.children << Item.new(ItemKind::InstanceVar, "@#{name}", f.range, name_range2, origin: Origin::Macro, detail: type || default,
          initializer: type.nil? && !default.nil?, order: child_order)
        child_order += 1_u32
      end
      init = Signature.new(params, nil, [] of String, nil, false, false, nil)
      rec.children.unshift Item.new(ItemKind::Def, "initialize", node.range, name_node.range, origin: Origin::Macro, signature: init, order: 0_u32)
      dest << rec
    end

    # -- macro conditionals ----------------------------------------------------

    # `{{ ... }}` pasted into a name (`def {{name.id}}`) or recovered under an
    # ERROR node is not a statement. A top-level or branch-body expression is.
    private def standalone_macro_expression?(node : Syntax::Node) : Bool
      return false if node.has_error?

      cur = node.parent
      while cur
        return false if cur.error? || cur.kind.method_def? || cur.kind.abstract_method_def? || cur.kind.macro_def?
        cur = cur.parent
      end

      # Recovery can leave the declaration keyword in an ERROR sibling
      # immediately before the splice. A separate broken statement does
      # not make this expression part of a name.
      if (prev = node.prev_sibling) && prev.error?
        gap = node.tree.text.byte_slice(prev.end_byte, node.start_byte - prev.end_byte)
        if !gap.includes?('\n') && prev.text.matches?(/(?:\A|\s)(?:def|macro|class|struct|module|enum|lib|fun|alias|annotation)(?:\s+self\.)?\s*\z/)
          return false
        end
      end
      true
    end

    # Drop a `{{ }}` whose range sits inside a declaration lowered from the
    # same body (`def {{name.id}}` recovered as a sibling of the splice).
    private def prune_covered_expressions(dest : Array(Item), inline_dest : Array(InlineMacro)) : Nil
      inline_dest.reject! do |im|
        next false unless im.kind.expression?
        dest.any? { |it| it.range.covers?(im.range) && it.range != im.range }
      end
    end

    private def record_inline(kind : InlineKind, node : Syntax::Node, owner : Item?, vis : Visibility) : Nil
      dest = owner ? owner.inline_macros : @inline_macros
      dest << InlineMacro.new(
        kind: kind,
        range: node.range,
        visibility: vis,
        doc: doc_for(node),
        annotations: [] of String,
        conditions: @conds.dup,
        text_hash: StableHash.hash(node.text),
        order: next_order,
      )
    end

    # `{% skip_file %}` / `{% skip_file if flag?(:...) %}` at file scope is
    # applied statically by `lower_top`. Unknown guards stay dynamic.
    private def static_top_level_skip?(node : Syntax::Node, owner : Item?) : Bool
      return false unless owner.nil?
      case sc = skip_file_cond(node)
      when true
        true
      when Cond
        !sc.has_unknown?
      else
        false
      end
    end

    # True when *node*'s condition, or any `{% elsif %}` in its else chain,
    # is unknown. A missing cond is unknown.
    private def macro_if_has_unknown?(node : Syntax::Node) : Bool
      cond = node.field(Syntax::Field::Cond).try { |c| Cond.parse(c) }
      return true if cond.nil? || cond.has_unknown?
      alt = node.field(Syntax::Field::Else)
      alt && alt.kind.macro_elsif? ? macro_if_has_unknown?(alt) : false
    end

    private def dynamic_macro_node?(node : Syntax::Node) : Bool
      k = node.kind
      return true if k.macro_for? || k.macro_expression? || k.macro_statement? || k.macro_var?
      (k.macro_if? || k.macro_unless? || k.macro_elsif?) && macro_if_has_unknown?(node)
    end

    # *body* holds a `{% for %}`, `{{ }}`, `{% %}`, `%var`, or an `{% if %}`
    # whose condition is unknown, at any depth.
    private def contains_dynamic_macro?(node : Syntax::Node) : Bool
      found = false
      node.walk do |n|
        found = true if dynamic_macro_node?(n)
        !found
      end
      found
    end

    private def lower_macro_if(node : Syntax::Node, dest : Array(Item), owner : Item?, vis : Visibility) : Nil
      cond = node.field(Syntax::Field::Cond).try { |c| Cond.parse(c) } || Cond::Unknown.new("?")
      cond = Cond::Not.new(cond) if node.kind.macro_unless?
      with_cond(cond) do
        node.field(Syntax::Field::Then).try { |b| lower_macro_body(b, dest, owner, vis) }
      end
      if alt = node.field(Syntax::Field::Else)
        with_cond(Cond::Not.new(cond)) do
          if alt.kind.macro_elsif?
            lower_macro_if(alt, dest, owner, vis)
          else
            alt.field(Syntax::Field::Body).try { |b| lower_macro_body(b, dest, owner, vis) }
          end
        end
      end
    end

    # A macro block body: its `macro_content` pieces (and `{{ }}` splices,
    # which stay inside those pieces) are reparsed as Crystal code.
    # `{% for %}`, `{% %}`, `{% if/unless %}`, and `{% begin %}` split the
    # pieces and are lowered in source order, so a `{% for %}` between two
    # defs is ordered between them. An unknown `{% if %}` and a dynamic
    # `{% begin %}` go through `lower_stmt` (recorded, then static fallback).
    #
    # The pieces between those splits are parsed apart, except when one of
    # them has errors alone and all of them parse cleanly as one text with
    # the splits left out as gaps: a nested `{% if %}` inside a statement
    # (`def f(a, {% if c %} @[A] {% end %} b)`) splits it in two broken
    # halves. A split's text is not spliced into the gapped parse (it's
    # lowered on its own, under its condition).
    private def lower_macro_body(body : Syntax::Node, dest : Array(Item), owner : Item?, vis : Visibility) : Nil
      # A plain branch: the tree's shared parse (IDE lookups use it too).
      if branch = @tree.macro_branch(body)
        lower_body(branch.root, dest, owner, vis: vis)
        return
      end

      pieces = [] of Array(TextRange)
      current = [] of TextRange
      body.named_children.each do |child|
        if child.kind.macro_content? || child.kind.macro_expression?
          current << child.range
        elsif macro_body_split?(child)
          pieces << current unless current.empty?
          current = [] of TextRange
        end
      end
      pieces << current unless current.empty?

      if pieces.size > 1
        parsed_pieces = [] of Syntax::Tree
        has_err = false
        begin
          pieces.each do |p|
            tree = Syntax::Parser.parse_ranges(@tree.text, p, @tree.line_index)
            parsed_pieces << tree
            if tree.has_error?
              has_err = true
              break
            end
          end
          if has_err
            joined_ok = Syntax::Parser.with_ranges(@tree.text, pieces.flatten, @tree.line_index) do |joined|
              if joined.has_error?
                false
              else
                lower_body(joined.root, dest, owner, vis: vis)
                lower_macro_splits(body, dest, owner, vis)
                true
              end
            end
            return if joined_ok
          end
          lower_macro_ordered(body, dest, owner, vis, parsed_pieces)
          return
        ensure
          parsed_pieces.each(&.dispose)
        end
      end

      lower_macro_ordered(body, dest, owner, vis)
    end

    # `{% for %}` / `{% %}` / `{% if/unless/begin %}`: not part of the
    # surrounding Crystal text. `{{ }}` is not a split (it can sit inside
    # a name or a parameter list).
    private def macro_body_split?(node : Syntax::Node) : Bool
      node.kind.macro_for? || node.kind.macro_statement? || node.kind.macro_if? ||
        node.kind.macro_unless? || node.kind.macro_begin?
    end

    # Gapped parse: the joined statement is already lowered. Splits (the
    # gap) are lowered after it.
    private def lower_macro_splits(body : Syntax::Node, dest : Array(Item), owner : Item?, vis : Visibility) : Nil
      body.named_children.each do |child|
        lower_stmt(child, dest, owner, vis) if macro_body_split?(child)
      end
    end

    # Source order: flush Crystal pieces as each split is reached, and
    # give a piece's trailing annotations to that split (they belong to
    # it, not to the next piece). Reuses any trees already parsed in
    # `lower_macro_body` so clean multi-piece bodies never parse twice.
    private def lower_macro_ordered(
      body : Syntax::Node,
      dest : Array(Item),
      owner : Item?,
      vis : Visibility,
      parsed_pieces : Array(Syntax::Tree)? = nil,
    ) : Nil
      pending_ranges = [] of TextRange
      pending_ann = [] of String
      piece_idx = 0
      body.named_children.each do |child|
        if child.kind.macro_content? || child.kind.macro_expression?
          pending_ranges << child.range
        elsif macro_body_split?(child)
          unless pending_ranges.empty?
            pending_ann = flush_macro_piece(pending_ranges, dest, owner, pending_ann, vis, parsed_pieces.try(&.[piece_idx]?))
            piece_idx += 1
            pending_ranges.clear
          end
          pending_ann = lower_macro_split(child, dest, owner, pending_ann, vis)
        end
      end
      unless pending_ranges.empty?
        flush_macro_piece(pending_ranges, dest, owner, pending_ann, vis, parsed_pieces.try(&.[piece_idx]?))
      end
    end

    private def flush_macro_piece(
      ranges : Array(TextRange),
      dest : Array(Item),
      owner : Item?,
      pending_ann : Array(String),
      vis : Visibility,
      parsed : Syntax::Tree?,
    ) : Array(String)
      if parsed
        lower_body(parsed.root, dest, owner, pending_ann, vis: vis)
      else
        flush_macro_ranges(ranges, dest, owner, pending_ann, vis)
      end
    end

    private def flush_macro_ranges(ranges : Array(TextRange), dest : Array(Item), owner : Item?,
                                   pending_ann : Array(String), vis : Visibility) : Array(String)
      return pending_ann if ranges.empty?
      Syntax::Parser.with_ranges(@tree.text, ranges, @tree.line_index) do |tree|
        lower_body(tree.root, dest, owner, pending_ann, vis: vis)
      end
    end

    private def prepend_annotations(list : Array(String), extra : Array(String)) : Nil
      extra.reverse_each { |ann| list.unshift(ann) }
    end

    private def lower_macro_split(child : Syntax::Node, dest : Array(Item), owner : Item?,
                                  pending_ann : Array(String), vis : Visibility) : Array(String)
      inline_dest = owner ? owner.inline_macros : @inline_macros
      macro_dest = owner ? owner.macro_calls : @macro_calls
      item_start = dest.size
      im_start = inline_dest.size
      mc_start = macro_dest.size
      lower_stmt(child, dest, owner, vis)
      unless pending_ann.empty?
        (item_start...dest.size).each { |idx| prepend_annotations(dest[idx].annotations, pending_ann) }
        (im_start...inline_dest.size).each { |idx| prepend_annotations(inline_dest[idx].annotations, pending_ann) }
        (mc_start...macro_dest.size).each { |idx| prepend_annotations(macro_dest[idx].annotations, pending_ann) }
      end
      [] of String
    end

    private def with_cond(cond : Cond, &) : Nil
      @conds.push(cond)
      yield
    ensure
      @conds.pop
    end

    # -- error recovery ---------------------------------------------------------

    # Inside an ERROR node, look for `keyword constant` sequences that began
    # a namespace whose `*_def` node was lost, and lower everything after
    # them as that namespace's body.
    private def lower_error(node : Syntax::Node, dest : Array(Item), owner : Item?, vis : Visibility) : Nil
      children = node.children
      i = 0
      while i < children.size
        child = children[i]
        if !child.named? && (kind = ERROR_KEYWORDS[child.type]?) &&
           (name = children[i + 1]?) && (name.kind.constant? || name.kind.generic_type?)
          ord = next_order
          path = name.text.lchop("::").split("::")
          header = TypeHeader.new(path, name.text.starts_with?("::"), [] of String, nil, nil, false, nil)
          ns = Item.new(kind, path.last, TextRange.new(child.start_byte, node.end_byte), name.range,
            visibility: vis, doc: doc_for(child), conditions: @conds.dup, header: header, order: ord)
          rest = children[(i + 2)..]
          with_child_scope do
            rest.each { |c| lower_stmt(c, ns.children, ns, Visibility::Public) if c.named? && !c.trivia? }
          end
          dest << ns
          return
        end
        lower_stmt(child, dest, owner, vis) if child.named? && !child.trivia?
        i += 1
      end
    end

    # -- helpers -------------------------------------------------------------

    private def item(kind, name, node, name_node, vis, *, detail = nil, initializer = false) : Item
      Item.new(kind, name, node.range, name_node.range, visibility: vis,
        doc: doc_for(node, ditto: kind.in?(DITTO_KINDS)), conditions: @conds.dup, detail: detail, initializer: initializer,
        order: next_order)
    end

    # Declarations the compiler resolves `:ditto:` for (with defs and
    # macros; `TopLevelVisitor#check_ditto`).
    DITTO_KINDS = {ItemKind::Constant, ItemKind::CVar}

    # The doc of the last declaration that takes part in `:ditto:`, with
    # or without one (the compiler's `@last_doc`; per file here).
    @last_doc : String? = nil

    # Doc comment: consecutive `#` lines directly above the declaration (or
    # above its annotations / visibility modifier), with no blank line.
    #
    # Read from source text rather than siblings: the grammar sometimes puts
    # a body's first comment outside the body node.
    private def doc_for(node : Syntax::Node, ditto = false) : String?
      doc = raw_doc(node)
      return doc unless ditto
      # `:ditto:` takes the previous declaration's doc; text after it is
      # appended after a blank line. Not recorded as the last doc.
      if stripped = doc.try(&.strip)
        return @last_doc if stripped == ":ditto:"
        if appendix = stripped.lchop?(":ditto:\n")
          appendix = appendix.lchop('\n')
          return @last_doc ? "#{@last_doc}\n\n#{appendix}" : appendix
        end
      end
      @last_doc = doc
    end

    private def raw_doc(node : Syntax::Node) : String?
      anchor = node
      while (parent = anchor.parent) && parent.kind.visibility_modifier?
        anchor = parent
      end
      index = @tree.line_index
      line = index.line_of(anchor.start_byte).to_i
      lines = [] of String
      while line > 0
        line -= 1
        text = line_text(index, line.to_u32).strip
        if text.starts_with?('#')
          lines.unshift(text.lchop('#').lchop(' '))
        elsif text.starts_with?("@[") && text.ends_with?(']')
          next
        else
          break
        end
      end
      lines.empty? ? nil : lines.join('\n')
    end

    private def line_text(index : LineIndex, line : UInt32) : String
      r = index.line_range(line)
      @tree.text.byte_slice(r.start, r.size)
    end

    private def annotation_text(node : Syntax::Node) : String
      node.text.lchop("@[").rchop("]")
    end

    private def string_value(node : Syntax::Node) : String
      node.named_children.select(&.kind.literal_content?).join(&.text)
    end
  end
end
