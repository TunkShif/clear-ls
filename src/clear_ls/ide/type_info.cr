require "./pseudo_docs"
require "./typing"
require "./alias_display"
require "./hint_format"

module ClearLS::IDE
  record InlayHint, offset : UInt32, label : String, kind : Symbol

  # Which inlay hints to compute (settings `inlayHints.*`).
  record InlayHintKinds, locals : Bool = true, block_params : Bool = true, return_types : Bool = true,
    aliases : Bool = true, ivars : Bool = true, max_type_length : Int32 = 0, shorten_types : Bool = true

  # Type-aware hover, method navigation, and inlay hints.
  class TypeInfo
    # Show alias names where the type was written as one (`inlayHints.aliases`).
    property aliases = true

    # The stdlib, for pseudo-method docs (`PseudoDocs`).
    property stdlib_dir : String? = nil

    def initialize(@state : FileState, @bodies : Bodies, @typing : Typing)
    end

    private def alias_display(body : HIR::Body, inf : Types::InferResult) : AliasDisplay?
      return nil unless @aliases
      AliasDisplay.new(body, inf, @typing, inf.ctx.ns)
    end

    private def table : Types::TypeTable
      @typing.table
    end

    MAX_VALUE_TEXT = 80

    # A constant (not a type) under the cursor, reference or declaration:
    # `NAME : T` from inference, the value text, then the doc. Nil when
    # the type is unknown (the declaration hover shows `NAME = value`).
    def const_hover(offset : UInt32, analysis : Analysis) : {String, TextRange}?
      if builtin = analysis.compiler_constant_at(offset)
        entry, range = builtin
        return {entry.markdown, range}
      end
      hit = analysis.resolve_path_at(offset).first? || return nil
      site = hit[:sites].first? || return nil
      return nil unless site.item.kind.constant?
      full_name = hit[:full_name]
      owner_path = full_name.rpartition("::")[0]
      map = @typing.def_map
      owner = owner_path.empty? ? Semantics::DefMap::PROGRAM : (map.lookup_path("::" + owner_path) || return nil)
      t = @typing.constant_type(site, owner)
      return nil if table.unknown?(t)
      md = String.build do |io|
        io << "```crystal
"
        io << site.item.visibility.to_s.downcase << ' ' unless site.item.visibility.public?
        io << full_name << " : " << table.to_s(t) << "
```"
        if value = site.item.detail
          io << "

= `" << value_text(value) << '`'
        end
        if doc = hit[:sites].find(&.item.doc).try { |s| Docs.for(map, s) }
          io << "

" << doc
        end
      end
      {md, hit[:range]}
    end

    # A constant's value as one line of at most MAX_VALUE_TEXT chars.
    private def value_text(value : String) : String
      line = value.lines.first?.try(&.strip) || ""
      cut = value.includes?('\n') || line.size > MAX_VALUE_TEXT
      line = line[0, MAX_VALUE_TEXT].rstrip if line.size > MAX_VALUE_TEXT
      (cut ? line + " …" : line).gsub('`', "'")
    end

    # Local under the cursor with its inferred type at that reference.
    def local_hover(offset : UInt32) : {String, TextRange}?
      hit = Locals.new(@state, @bodies).binding_at(offset) || return nil
      body, b, ref = hit
      _, inf = @typing.infer_at(@state, @bodies, offset) || return nil
      expr, t = local_type(body, b, ref, inf)
      ty = table.unknown?(t) ? b.restriction : table.to_s(t)
      aliased = table.unknown?(t) ? nil : alias_display(body, inf).try do |ad|
        if expr && (body.exprs.any? { |x| (x.kind.assign? || x.kind.type_decl?) && x.children.first? == expr.id })
          ad.target(expr.id)
        else
          ad.binding(b.id, t)
        end
      end
      md = "```crystal\n#{b.name}#{(aliased || ty) ? " : #{aliased || ty}" : ""}\n```\n\n#{KIND_NAMES[b.kind]}"
      md += "\n\n= `#{ty}`" if aliased && aliased != ty
      # `x : T = v`: the flow type above, the declaration as a note when it
      # differs.
      if b.kind.type_decl? && (r = b.restriction) && ty && ty != r
        md += " (declared `#{r}`)"
      end
      {md, ref.range}
    end

    # Flow-sensitive: a read has the type at its program point, a write
    # the assigned type; params and block args (no expression) their
    # declared/joined type.
    private def local_type(body : HIR::Body, b : HIR::Binding, ref : HIR::Reference, inf : Types::InferResult) : {HIR::Expr?, Types::TyId}
      expr = body.exprs.find { |e| e.range == ref.range && e.binding == b.id }
      t = expr.try { |e| inf.types[e.id]? } || inf.binding_type(b.id)
      t = inf.binding_type(b.id) if table.unknown?(t) && !(ref.kind.read? && expr)
      {expr, t}
    end

    # Type of the value under the cursor, for type definition: a local,
    # `@x`/`@@x`, `self`, a literal, or a call's result. Nil when there is
    # none or it is unknown.
    def type_at(offset : UInt32) : Types::TyId?
      t = if hit = Locals.new(@state, @bodies).binding_at(offset)
            body, b, ref = hit
            @typing.infer_at(@state, @bodies, offset).try { |(_, inf)| local_type(body, b, ref, inf)[1] }
          elsif hit = ivar_type(offset)
            hit[0]
          elsif hit = self_type_at(offset)
            hit[0]
          elsif hit = literal_type(offset)
            hit[0]
          elsif hit = call_at(offset)
            hit[2]
          end
      t && !table.unknown?(t) ? t : nil
    end

    KIND_NAMES = {
      HIR::BindingKind::Param      => "parameter",
      HIR::BindingKind::BlockParam => "block parameter",
      HIR::BindingKind::BlockArg   => "block argument",
      HIR::BindingKind::Local      => "local variable",
      HIR::BindingKind::RescueVar  => "rescued exception",
      HIR::BindingKind::TypeDecl   => "local variable",
      HIR::BindingKind::MacroVar   => "macro variable",
    }

    # Call whose method name is under the cursor, with its candidates.
    def call_at(offset : UInt32) : {HIR::Expr, Array(Types::MethodMatch), Types::TyId?}?
      body = @bodies.at(offset) || return nil
      call = body.exprs.find do |e|
        e.kind.call? && (nr = e.name_range) && nr.start <= offset && offset <= nr.end
      end
      call || return nil
      _, inf = @typing.infer_at(@state, @bodies, offset) || return nil
      call.name || return nil
      res = inf.resolutions[call.id]? || begin
        _, live = @typing.infer_at_live(@state, @bodies, offset) || return nil
        live.resolve_call(call)
      end
      # Viable overloads; the whole family when none fits (unfinished or
      # wrong calls), so navigation still works.
      matches = res.candidates.empty? ? res.family : res.matches
      # No declaration fits but the call is typed: a compiler-generated
      # method (number operators from `{% for %}` in primitives.cr). The
      # family (`Number#+()` unary) would be misleading.
      if res.candidates.empty? && (rt = inf.types[call.id]?) && !table.unknown?(rt)
        matches = [] of Types::MethodMatch
      end
      {call, matches, inf.types[call.id]?}
    end

    # `@x` / `@@x` anywhere in the file: declared type from the owner and
    # its ancestors (`@x : T`, accessors, `initialize(@x : T)`), else the
    # type inferred at this expression.
    def var_hover(offset : UInt32) : {String, TextRange}?
      t, node, owner = ivar_type(offset) || return nil
      name = node.text
      cvar = node.kind.class_var?
      map = @typing.def_map
      ty = table.unknown?(t) ? declared_text(owner, name, cvar) : table.to_s(t)
      kind = cvar ? "class variable" : "instance variable"
      owner_name = owner.try { |o| map[o].full_name }
      md = String.build do |io|
        io << "```crystal
" << name
        io << " : " << ty if ty
        io << "
```

" << kind
        io << " of `" << owner_name << '`' if owner_name
        io << " (type from the compiler)" if owner && compiler_ivar?(map, owner, name)
      end
      {md, node.range}
    end

    # `@x` / `@@x` under the cursor: its type (declared, else inferred at
    # this expression), the node and the owner type.
    private def ivar_type(offset : UInt32) : {Types::TyId, Syntax::Node, Semantics::TypeId?}?
      node = @state.tree.node_at(offset, offset, named: true) || return nil
      return nil unless node.kind.instance_var? || node.kind.class_var?
      map = @typing.def_map
      ns = map.namespace_at(@state.id, offset)
      owner = ns == Semantics::DefMap::PROGRAM ? nil : ns
      ctx = Types::DefContext.new(ns, @typing.self_type(ns), owner.try { |o| map[o].type_params } || [] of String)
      t = @typing.ivar_type(owner, node.text, node.kind.class_var?, ctx)
      if table.unknown?(t) && (hit = @typing.infer_at(@state, @bodies, offset))
        body, inf = hit
        body.exprs.each do |e|
          next unless e.range == node.range
          et = inf.types[e.id]? || next
          t = et unless table.unknown?(et)
        end
      end
      {t, node, owner}
    end

    private def compiler_ivar?(map : Semantics::DefMap, owner : Semantics::TypeId, name : String) : Bool
      return false if map.ancestors(owner).any? { |a| map[a].members[name]?.try &.any? { |s| !s.item.origin.compiler? && !s.item.origin.assigned_or_param? } }
      map.ancestors(owner).any? { |a| map[a].members[name]?.try &.any?(&.item.origin.compiler?) }
    end

    # Definition of `@x` / `@@x` at *offset*: the sites of the nearest
    # ancestor that has any, strongest category first: a declaration
    # (`@x : T`, `@x = v` in the type body), an accessor macro (its name),
    # `def ...(@x)` params, else every `@x = v` assignment in defs.
    # Compiler-only ivars point at the type (no better location).
    def ivar_definitions(offset : UInt32) : Array(Semantics::Site)
      node = @state.tree.node_at(offset, offset, named: true) || return [] of Semantics::Site
      return [] of Semantics::Site unless node.kind.instance_var? || node.kind.class_var?
      ivar_sites(node.text, node.kind.class_var?, @typing.def_map.namespace_at(@state.id, offset))
    end

    def ivar_sites(name : String, cvar : Bool, ns : Semantics::TypeId) : Array(Semantics::Site)
      map = @typing.def_map
      return [] of Semantics::Site if ns == Semantics::DefMap::PROGRAM
      kind = cvar ? Items::ItemKind::ClassVar : Items::ItemKind::InstanceVar
      map.ancestors(ns).each do |anc|
        sites = (map[anc].members[name]? || [] of Semantics::Site).select(&.item.kind.==(kind))
        next if sites.empty?
        {% for cat in [:source, :macro, :param, :assigned] %}
          picked = sites.select { |s| ivar_category(s) == {{cat}} }
          return picked unless picked.empty?
        {% end %}
        return sites # compiler facts
      end
      [] of Semantics::Site
    end

    private def ivar_category(s : Semantics::Site) : Symbol
      case s.item.origin
      in .source?   then :source
      in .macro?    then :macro
      in .param?    then :param
      in .assigned? then :assigned
      in .compiler? then :compiler
      end
    end

    # Restriction text of a declaration when it does not parse to a type.
    # `detail` is a written type only for `@x : T`: initializer sites
    # (`@x = v`, accessor and record defaults) store the value text, so
    # they are skipped.
    private def declared_text(owner : Semantics::TypeId?, name : String, cvar : Bool) : String?
      owner || return nil
      map = @typing.def_map
      kind = cvar ? Items::ItemKind::ClassVar : Items::ItemKind::InstanceVar
      site = map.lookup_member(owner, name).find(&.item.kind.==(kind)) || return nil
      return nil if site.item.initializer?
      site.item.detail
    end

    # `self` in a body: the instance type, or the metaclass inside
    # `def self.foo` / at class-body level. (`self` as a def receiver is
    # `def_hover`.)
    def self_hover(offset : UInt32) : {String, TextRange}?
      t, node, ns = self_type_at(offset) || return nil
      ty = t && !table.unknown?(t) ? table.to_s(t) : nil
      md = String.build do |io|
        io << "```crystal
self"
        io << " : " << ty if ty
        io << "
```"
        io << "

top-level `self` (the program)" if ns == Semantics::DefMap::PROGRAM
        if t && table[t].kind.metaclass?
          io << "

the class itself (class method or type body)"
        elsif ty
          io << "

the current instance"
        end
      end
      {md, node.range}
    end

    # `self` under the cursor (not a def receiver): its type (nil at the
    # top level when unknown), the node and the namespace.
    private def self_type_at(offset : UInt32) : {Types::TyId?, Syntax::Node, Semantics::TypeId}?
      node = @state.tree.node_at(offset, offset, named: true) || return nil
      return nil unless node.kind.self_node?
      parent = node.parent
      return nil if parent && (parent.kind.method_def? || parent.kind.abstract_method_def?) &&
                    parent.fields(Syntax::Field::ClassNode).includes?(node)
      t = nil.as(Types::TyId?)
      if hit = @typing.infer_at(@state, @bodies, offset)
        body, inf = hit
        e = body.exprs.find { |x| x.kind.self? && x.range == node.range }
        t = e.try { |x| inf.types[x.id]? }
      end
      ns = @typing.def_map.namespace_at(@state.id, offset)
      if t.nil? || table.unknown?(t)
        # Class bodies (no def): self is the type itself.
        t = ns == Semantics::DefMap::PROGRAM ? nil : table.metaclass(@typing.self_type(ns))
      end
      {t, node, ns}
    end

    LITERAL_KINDS = [Syntax::Kind::Integer, Syntax::Kind::FloatNode, Syntax::Kind::CharNode,
                     Syntax::Kind::SymbolNode, Syntax::Kind::RegexNode, Syntax::Kind::NilNode,
                     Syntax::Kind::TrueNode, Syntax::Kind::FalseNode]

    # Number/char/symbol/regex/nil/bool literals: the literal's type
    # (`1_u8` → UInt8). Strings are left alone (hovering text is noise).
    def literal_hover(offset : UInt32) : {String, TextRange}?
      t, node = literal_type(offset) || return nil
      {"```crystal\n#{table.to_s(t)}\n```\n\nliteral", node.range}
    end

    private def literal_type(offset : UInt32) : {Types::TyId, Syntax::Node}?
      node = @state.tree.node_at(offset, offset, named: true) || return nil
      return nil unless LITERAL_KINDS.includes?(node.kind)
      t = nil.as(Types::TyId?)
      if hit = @typing.infer_at(@state, @bodies, offset)
        body, inf = hit
        t = body.exprs.find { |e| e.kind.literal? && e.range == node.range }.try { |e| inf.types[e.id]? }
      end
      t ||= Types::Infer.value_text_type(node.text, table, Semantics::DefMap::PROGRAM)
      return nil if table.unknown?(t)
      {t, node}
    end

    # `{name: v}` key: the value's type. `x += v` operator: the method it
    # calls and the result.
    def key_or_op_hover(offset : UInt32) : {String, TextRange}?
      node = @state.tree.node_at(offset, offset, named: true) || return nil
      parent = node.parent || return nil
      hit = @typing.infer_at(@state, @bodies, offset) || return nil
      body, inf = hit
      if parent.kind.named_expr? && parent.field(Syntax::Field::Name) == node && parent.parent.try(&.kind.named_tuple?)
        value = parent.named_children.find { |c| c != node } || return nil
        e = body.exprs.find { |x| x.range == value.range && !x.kind.seq? } || return nil
        t = inf.types[e.id]? || return nil
        return nil if table.unknown?(t)
        return {"```crystal\n#{node.text.rchop(':')} : #{table.to_s(t)}\n```\n\nnamed tuple key", node.range}
      end
      if node.kind.operator? && parent.kind.op_assign?
        e = body.exprs.find { |x| x.kind.op_assign? && x.range == parent.range } || return nil
        t = inf.types[e.id]? || return nil
        return nil if table.unknown?(t)
        return {"```crystal\n#{node.text} : #{table.to_s(t)}\n```\n\ncompound assignment", node.range}
      end
      nil
    end

    # `getter x : T` & co. on the macro name: the methods it generates
    # (from the item tree), then the macro's own documentation.
    # On an accessor macro (`property`) or the name it declares (`name`
    # in `property name = "x"`): the generated methods.
    def accessor_macro_hover(offset : UInt32) : {String, TextRange}?
      node = @state.tree.node_at(offset, offset, named: true) || return nil
      map = @typing.def_map
      ns = map.namespace_at(@state.id, offset)
      generated = [] of Items::Item
      call = node.parent
      if call && call.kind.call? && call.field(Syntax::Field::Method) == node && call.field(Syntax::Field::Receiver).nil?
        # The macro name is a call: the macro, when it resolves.
        if hit = method_hover(offset)
          return hit
        end
        map[ns].each_member_site do |s|
          next unless s.file == @state.id && s.item.origin.macro? && !s.item.exact_source? && s.item.expansion.nil? && s.item.range == call.range
          generated << s.item if s.item.kind.def?
        end
        macro_name = node.text
      else
        map[ns].each_member_site do |s|
          next unless s.file == @state.id && s.item.origin.macro? && !s.item.exact_source? && s.item.expansion.nil? && s.item.kind.def? && s.item.name_range == node.range
          generated << s.item
        end
        call = node
        while call && !call.kind.call?
          call = call.parent
        end
        macro_name = call.try(&.field_text(Syntax::Field::Method)) || "a macro"
      end
      return nil if generated.empty?
      owner = map[ns].full_name
      md = String.build do |io|
        io << "```crystal\n"
        generated.sort_by!(&.name).each do |it|
          io << "def " << owner << (it.signature.try(&.receiver) ? "." : "#") << it.name << typed_accessor(ns, it, macro_name) << '\n'
        end
        io << "```\n\ngenerated by `" << macro_name << '`'
      end
      {md, node.range}
    end

    # The signature of an accessor def with the ivar's type where none
    # is written: `() : String` for `name`, `(name : String)` for
    # `name=`. `getter! x` also defines `x?`: nilable.
    private def typed_accessor(ns : Semantics::TypeId, item : Items::Item, macro_name : String) : Items::Signature?
      sig = item.signature || return nil
      return sig unless item.name[0].letter? || item.name[0] == '_'
      class_level = !sig.receiver.nil?
      ivar = (class_level ? "@@" : "@") + item.name.rchop('=').rstrip("?!")
      ctx = Types::DefContext.new(ns, @typing.self_type(ns), @typing.def_map[ns].type_params)
      t = @typing.ivar_type(ns, ivar, class_level, ctx)
      return sig if table.unknown?(t)
      if item.name.ends_with?('=')
        params = sig.params.map { |p| p.restriction ? p : p.copy_with(restriction: table.to_s(t)) }
        return sig.copy_with(params: params)
      end
      return sig if sig.return_type
      t = table.nilable(t) if macro_name.ends_with?('!') && item.name.ends_with?('?')
      sig.copy_with(return_type: table.to_s(t))
    end

    # Params of bodyless defs (`abstract def`, `macro`, `fun`) have no HIR
    # body; show the declared restriction.
    def decl_param_hover(offset : UInt32) : {String, TextRange}?
      node = @state.tree.node_at(offset, offset, named: true) || return nil
      param = node.parent || return nil
      return nil unless (param.kind.param? || param.kind.fun_param?) && param.field(Syntax::Field::Name) == node
      d = param.parent.try(&.parent) || return nil
      return nil unless d.kind.abstract_method_def? || d.kind.macro_def? || d.kind.fun_def?
      type = param.field_text(Syntax::Field::Type)
      kind = d.kind.macro_def? ? "macro parameter" : "parameter"
      {"```crystal\n#{node.text}#{type ? " : #{type}" : ""}\n```\n\n#{kind}", node.range}
    end

    # On a def's name or its `self.` receiver: the declaration's signature.
    def def_hover(offset : UInt32) : {String, TextRange}?
      node = @state.tree.node_at(offset, offset, named: true) || return nil
      def_node = node.parent || return nil
      return nil unless def_node.kind.method_def? || def_node.kind.abstract_method_def? || def_node.kind.macro_def?
      name_node = def_node.field(Syntax::Field::Name)
      recv_node = def_node.fields(Syntax::Field::ClassNode).find(&.named?)
      return nil unless node == name_node || (recv_node && node == recv_node && recv_node.kind.self_node?)
      map = @typing.def_map
      ns = map.namespace_at(@state.id, name_node ? name_node.start_byte : def_node.start_byte)
      site = map[ns].members.each_value.flat_map(&.itself).find do |s|
        s.file == @state.id && s.item.range.start == def_node.start_byte
      end || return nil
      item = site.item
      owner = map[ns].full_name
      md = String.build do |io|
        io << "```crystal
"
        io << item.visibility.to_s.downcase << ' ' unless item.visibility.public?
        io << (item.kind.macro? ? "macro " : "def ")
        io << owner << (item.signature.try(&.receiver) ? "." : "#") unless owner.empty?
        io << item.name << item.signature << "
```"
        if item.kind.def?
          sig = item.signature
          if sig && sig.return_type.nil?
            if rt = inferred_return(def_node)
              io << "\n\n→ `" << rt << "` (inferred)"
            end
          elsif sig && (nt = narrowed_return(def_node, site, ns))
            io << "\n\n→ `" << nt << "` (inferred)"
          end
        end
        if node == recv_node && !owner.empty?
          io << "

class method: `self` is `" << owner << ".class`"
        end
        if doc = Docs.for(map, site)
          io << "

" << doc
        end
      end
      {md, node.range}
    end

    def method_hover(offset : UInt32) : {String, TextRange}?
      call, matches, ret = call_at(offset) || return nil
      if (m = matches.first?) && (c_md = c_decl_markdown(m.site, m.owner, ret))
        return {c_md, call.name_range.not_nil!}
      end
      if matches.empty?
        # No declaration fits but the call is typed: a compiler-defined
        # method (`Proc#call`, number primitives), or a member of a type
        # the receiver was narrowed from (a setter's type is the value's).
        return nil unless ret && !table.unknown?(ret)
        inf = @typing.infer_at(@state, @bodies, offset).try(&.[1])
        recv = call.receiver.try { |r| inf.try(&.type_of(r)) }
        # `x.is_a?(T)`, `x.as(T)`, ...: documented as Object pseudo-methods.
        if call.receiver && (pe = PseudoDocs.lookup(@stdlib_dir, "Object##{call.name}"))
          md = PseudoDocs.markdown(pe)
          md += "\n\n→ `#{table.to_s(ret)}`" unless table.unknown?(ret)
          return {md, call.name_range.not_nil!}
        end
        # `E.new` of a type without any `initialize`: the generated `new()`.
        if call.name == "new" && recv && (rt = table[recv]).kind.metaclass? && (id = table[rt.args[0]].def_id) &&
           Types::Constructors.of(@typing.def_map, id).any?(&.site.nil?)
          md = "```crystal\ndef #{table.to_s(rt.args[0])}.new() : #{table.to_s(ret)}\n```\n\ngenerated (no `initialize`)"
          return {md, call.name_range.not_nil!}
        end
        md = String.build do |io|
          io << "```crystal
"
          io << table.to_s(recv) << '#' if recv && !table.unknown?(recv)
          io << call.name << " : " << table.to_s(ret) << "\n```\n\n"
          if inf.try(&.builtin_typed?(call.id))
            io << "compiler-defined (no source declaration)"
          else
            io << "no declaration found"
            io << " on `" << table.to_s(recv) << '`' if recv && !table.unknown?(recv)
          end
        end
        return {md, call.name_range.not_nil!}
      end
      map = @typing.def_map
      md = String.build do |io|
        io << "```crystal\n"
        ctor_t = constructor_type(call, matches, ret)
        matches.first(5).each do |m|
          owner = map[m.owner].full_name
          sig = m.site.item.signature
          io << (m.site.item.kind.macro? ? "macro " : "def ")
          if ctor_t && sig && Types::Constructors.generated?(m)
            # `def Bar.new(foo : Foo) : Bar` for `initialize(@foo : Foo)`.
            io << ctor_t << ".new" << Types::Constructors.as_new(sig) << " : " << ctor_t << '\n'
            next
          end
          io << owner << (sig.try(&.receiver) ? "." : "#") unless owner.empty?
          io << m.site.item.name << sig << '\n'
        end
        io << "# … #{matches.size - 5} more overloads\n" if matches.size > 5
        io << "```"
        # A generated `new`'s label already ends in the type.
        if ret && !table.unknown?(ret) && !(ctor_t && matches.all? { |m| Types::Constructors.generated?(m) })
          io << "\n\n→ `" << table.to_s(ret) << '`'
        end
        first = matches.first
        if ctor_t && Types::Constructors.generated?(first)
          io << "\n\ngenerated from `" << map[first.owner].full_name << "#initialize`"
        end
        if doc = Docs.for(@typing.def_map, first.site)
          io << "\n\n" << doc
        end
        if !(ctor_t && Types::Constructors.generated?(first)) && (note = generated_note(first.site))
          io << "\n\n" << note
        end
      end
      {md, call.name_range.not_nil!}
    end

    # The instance type a `T.new(...)` call constructs (`T` as written on
    # the receiver, `MyBox(Int32)` when the arguments bind it); nil for
    # other calls.
    private def constructor_type(call : HIR::Expr, matches : Array(Types::MethodMatch), ret : Types::TyId?) : String?
      return nil unless call.name == "new" && matches.any? { |m| Types::Constructors.generated?(m) }
      if ret && !table.unknown?(ret) && matches.all? { |m| Types::Constructors.generated?(m) }
        return table.to_s(ret)
      end
      # `new(...)` inside a class method: the type that declares it.
      r = call.receiver || return @typing.def_map[matches.first.owner].full_name
      recv = @typing.infer_at(@state, @bodies, call.range.start).try { |(_, inf)| inf.type_of(r) } || return nil
      rt = table[recv]
      rt.kind.metaclass? ? table.to_s(rt.args[0]) : nil
    end

    # "generated by `property`" for a def from a macro; nil for other
    # defs and for the enum predicates the compiler defines (lowered as
    # macro items, with no macro call around them).
    def generated_note(site : Semantics::Site) : String?
      if g = @typing.generator(site)
        "generated by `#{g}`"
      elsif site.item.origin.compiler?
        "generated by a macro"
      end
    end

    # On the name in a C binding declaration (`fun cos`, `$errno`, a lib
    # struct/union field): the same text as at its uses.
    def c_decl_hover(offset : UInt32) : {String, TextRange}?
      map = @typing.def_map
      ns = map.namespace_at(@state.id, offset)
      map[ns].each_member_site do |site|
        next unless site.file == @state.id && site.item.name_range.touches?(offset)
        md = c_decl_markdown(site, ns) || next
        return {md, site.item.name_range}
      end
      # `fun strerror_r = __xpg_strerror_r(...)`: the C name.
      node = @state.tree.node_at(offset, offset, named: true) || return nil
      node = node.parent.not_nil! if node.kind.literal_content? && node.parent
      fun_node = node.parent || return nil
      return nil unless fun_node.kind.fun_def? && fun_node.field(Syntax::Field::RealName) == node
      map[ns].each_member_site do |site|
        next unless site.file == @state.id && site.item.kind.fun? && site.item.range == fun_node.range
        md = c_decl_markdown(site, ns) || next
        return {md, node.range}
      end
      nil
    end

    # Hover text of a C binding declaration (`fun`, `$var`, lib struct or
    # union field) in *owner*; nil for anything else. *ret*: the type at
    # the use, when known.
    def c_decl_markdown(site : Semantics::Site, owner : Semantics::TypeId, ret : Types::TyId? = nil) : String?
      item = site.item
      return nil unless item.kind.fun? || item.kind.c_var? || item.kind.c_field?
      full = @typing.def_map[owner].full_name
      String.build do |io|
        io << "```crystal\n"
        case item.kind
        when .fun?
          io << "fun " << full << '.' << item.name
          sig = item.signature
          io << sig if sig
          if real = sig.try(&.real_name)
            io << "\n```\n\nC name: `" << real.strip('"') << '`'
          else
            io << "\n```"
          end
        when .c_var?
          io << full << "." << item.name.lchop('$') << " : " << item.detail << "\n```\n\nC global variable `$" << item.name.lchop('$') << '`'
        else
          io << full << '#' << item.name << " : " << item.detail << "\n```\n\n"
          io << (@typing.def_map[owner].kind.c_union? ? "union field" : "struct field")
        end
        if ret && !table.unknown?(ret) && item.kind.fun?
          io << "\n\n→ `" << table.to_s(ret) << '`'
        end
        if doc = Docs.for(@typing.def_map, site)
          io << "\n\n" << doc
        end
      end
    end

    def method_definitions(offset : UInt32) : Array(Semantics::Site)
      _, matches, _ = call_at(offset) || return [] of Semantics::Site
      matches.map(&.site).uniq
    end

    # `: Type` after locals at their declaration, when inferred and not
    # obvious from a literal or `.new` on the right-hand side.
    # Return type of an unannotated def's body, inferred with its declared
    # param types (unrestricted params unknown); nil when unknown.
    def inferred_return(def_node : Syntax::Node) : String?
      _, inf = def_infer(def_node) || return nil
      t = inf.return_type
      return nil if table.unknown?(t)
      table.to_s(t)
    end

    # The narrowed body type of an annotated def (same rule call sites
    # use); nil when the annotation stays.
    private def narrowed_return(def_node : Syntax::Node, site : Semantics::Site, ns : Semantics::TypeId) : String?
      _, inf = def_infer(def_node) || return nil
      t = inf.narrowed_return(site, ns) || return nil
      table.to_s(t)
    end

    # The inference of the def's own body (`def_node` is the def); nil
    # when it has none or the position landed elsewhere.
    private def def_infer(def_node : Syntax::Node) : {HIR::Body, Types::InferResult}?
      body, inf = @typing.infer_at(@state, @bodies, def_node.start_byte + 1) || return nil
      return nil unless body.range == def_node.range
      {body, inf}
    end

    def inlay_hints(range : TextRange, kinds = InlayHintKinds.new) : Array(InlayHint)
      hints = [] of InlayHint
      seen = Set(UInt32).new
      return_hints(range, hints, kinds) if kinds.return_types
      ivar_hints(range, hints, kinds) if kinds.ivars
      return hints unless kinds.locals || kinds.block_params
      each_body_in(range, kinds) do |body, inf|
        ad = kinds.aliases ? alias_display(body, inf) : nil
        body.bindings.each do |b|
          next unless (b.kind.local? && kinds.locals) || (b.kind.block_arg? && kinds.block_params)
          # Class/module bodies: `getter x = ...` arguments look like locals.
          next if body.scope(b.scope).kind.def? && b.scope.value != 0
          next if in_type_body?(b.name_range.start)
          # `->(x : T) { }`: the type is written next to the name.
          next if b.kind.block_arg? && b.restriction
          decl = b.name_range
          next unless range.touches?(decl.start) && seen.add?(decl.end)
          # The type assigned at the declaration, not the join of all writes
          # (`x = 1; x = "s"` hints `x : Int32`).
          decl_e = body.exprs.find { |e| e.range == decl && e.binding == b.id && e.kind.local_ref? }
          t = decl_e.try { |e| inf.types[e.id]? } || inf.binding_type(b.id)
          next if table.unknown?(t)
          next if b.kind.local? && obvious?(body, b)
          # Assignments: the assigned value's spelling; block args: what
          # their call's receiver carries.
          raw = (decl_e ? ad.try(&.target(decl_e.id)) : ad.try(&.binding(b.id, t))) || table.to_s(t)
          label = format_hint_type(raw, inf.ctx.ns, kinds)
          hints << InlayHint.new(decl.end, ": #{label}", :type)
        end
      end
      hints.sort_by!(&.offset)
    end

    private def format_hint_type(raw : String, ns : Semantics::TypeId, kinds : InlayHintKinds) : String
      shortened = kinds.shorten_types ? HintFormat.shorten(raw, @typing.def_map, ns) : raw
      HintFormat.cap(shortened, kinds.max_type_length)
    end

    # `def foo(x)` → ` : Int32` after the param list, for defs without a
    # return type whose body's type is known.
    private def return_hints(range : TextRange, hints : Array(InlayHint), kinds : InlayHintKinds) : Nil
      map = @typing.def_map
      @state.tree.walk_code do |n|
        next false if n.end_byte < range.start || n.start_byte > range.end
        if n.kind.method_def?
          if n.field(Syntax::Field::Type).nil? && (name = n.field(Syntax::Field::Name)) && name.text != "initialize"
            anchor = header_end(n, name)
            if range.touches?(anchor) && (rt = inferred_return(n))
              ns = map.namespace_at(@state.id, anchor)
              hints << InlayHint.new(anchor, " : #{format_hint_type(rt, ns, kinds)}", :type)
            end
          end
          next false
        end
        true
      end
    end

    # `property name = "x"` → ` : String` after the name: ivars and cvars
    # declared without a type by an accessor macro, a `record` field, or
    # `@x = v` in a type body; their type as the owner declares it
    # (initializer value, `initialize(@x : T)`, compiler facts).
    private def ivar_hints(range : TextRange, hints : Array(InlayHint), kinds : InlayHintKinds) : Nil
      map = @typing.def_map
      map.types_in(@state.id).each do |owner|
        info = map[owner]
        info.each_member_site do |site|
          item = site.item
          next unless site.file == @state.id && (item.kind.instance_var? || item.kind.class_var?)
          next if item.origin.macro? && !item.exact_source? && !item.expansion.nil?
          next unless (item.origin.macro? && !item.exact_source?) || item.initializer?
          anchor = item.name_range.end
          next unless range.touches?(anchor) && !typed_after?(anchor)
          cvar = item.kind.class_var?
          ctx = Types::DefContext.new(owner, @typing.self_type(owner), info.type_params)
          t = @typing.ivar_type(owner, item.name, cvar, ctx)
          next if table.unknown?(t)
          hints << InlayHint.new(anchor, " : #{format_hint_type(table.to_s(t), owner, kinds)}", :type)
        end
      end
    end

    # `name : T` (a written type) after *offset*.
    private def typed_after?(offset : UInt32) : Bool
      text = @state.text
      i = offset.to_i
      while i < text.bytesize && text.byte_at(i) == ' '.ord
        i += 1
      end
      # `:` of a type, not `::`.
      i + 1 < text.bytesize && text.byte_at(i) == ':'.ord && text.byte_at(i + 1) != ':'.ord
    end

    # End of a def header without its return type: after the `)` that
    # closes the params (the `param_list` node stops before it), else
    # after the name. Empty parens `def foo()` have no `param_list`,
    # only the `(` `)` tokens after the name.
    private def header_end(def_node : Syntax::Node, name : Syntax::Node) : UInt32
      if params = def_node.field(Syntax::Field::Params)
        sib = params.next_sibling
        return sib && sib.type == ")" ? sib.end_byte : params.end_byte
      end
      if (open = name.next_sibling) && open.type == "(" &&
         (close = open.next_sibling) && close.type == ")"
        return close.end_byte
      end
      name.end_byte
    end

    private def in_type_body?(offset : UInt32) : Bool
      node = @state.tree.node_at(offset, offset + 1)
      while n = node
        return false if n.kind.method_def? || n.kind.block?
        return true if n.kind.class_def? || n.kind.struct_def? || n.kind.module_def?
        node = n.parent
      end
      false
    end

    # The value is a literal, `T.new(...)`, `uninitialized T` or
    # `v.as(T)`, so the type is visible.
    private def obvious?(body : HIR::Body, b : HIR::Binding) : Bool
      assign = body.exprs.find do |e|
        (e.kind.assign? || e.kind.type_decl?) && e.children.first?.try { |c| body.expr(c).binding == b.id }
      end
      return true if body.exprs.any? { |e| e.kind.type_decl? && e.binding == b.id }
      value = assign.try { |a| a.children[1]?.try { |v| body.expr(v) } } || return false
      return true if value.kind.literal?
      return true if value.syntax.uninitialized_var?
      return true if value.kind.call? && value.name == "as" && value.type_text
      value.kind.call? && value.name == "new" && value.receiver.try { |r| body.expr(r).kind.const? } || false
    end

    private def each_body_in(range : TextRange, kinds : InlayHintKinds, & : HIR::Body, Types::InferResult ->) : Nil
      starts = [] of UInt32
      @state.tree.walk_code do |n|
        next false if n.end_byte < range.start || n.start_byte > range.end
        starts << n.start_byte + 1 if n.kind.method_def?
        true
      end
      # By range: a file body starts where a leading def does.
      done = Set(TextRange).new
      file_body = @bodies.file_body
      done << file_body.range
      starts.each do |s|
        body = @bodies.at(s) || next
        next unless done.add?(body.range)
        next unless body_has_hint_candidate?(body, range, kinds)
        yield body, @typing.infer_body(@state, body)
      end
      # The file body last, as `at(0)` (not by offset: 0 may be inside a
      # def that opens the file).
      return unless body_has_hint_candidate?(file_body, range, kinds)
      yield file_body, @typing.infer_body(@state, file_body)
    end

    private def body_has_hint_candidate?(body : HIR::Body, range : TextRange, kinds : InlayHintKinds) : Bool
      body.bindings.any? do |b|
        next false unless (b.kind.local? && kinds.locals) || (b.kind.block_arg? && kinds.block_params)
        next false if body.scope(b.scope).kind.def? && b.scope.value != 0
        next false if b.kind.block_arg? && b.restriction
        next false unless range.touches?(b.name_range.start)
        next false if b.kind.local? && obvious?(body, b)
        !in_type_body?(b.name_range.start)
      end
    end
  end
end
