require "./def_map"
require "./host_read"
require "./decl_type_expr"
require "../macros/interpreter"
require "../base/stable_hash"
require "../syntax/tree"

module ClearLS::Semantics
  struct FlagRead < HostRead
    getter name : String
    getter value : Bool

    def initialize(@name : String, @value : Bool)
    end

    def question : String
      "F\0#{@name}"
    end

    def answer : UInt64
      @value ? 1_u64 : 0_u64
    end

    def matches?(
      def_map : DefMap,
      flags : Set(String),
      crystal_version : String?,
      node_loader : Site -> Syntax::Node?,
    ) : Bool
      flags.includes?(@name) == @value
    end
  end

  struct VersionRead < HostRead
    getter value : String?

    def initialize(@value : String?)
    end

    def question : String
      "V"
    end

    def answer : UInt64
      StableHash.hash(@value || "\0nil")
    end

    def matches?(
      def_map : DefMap,
      flags : Set(String),
      crystal_version : String?,
      node_loader : Site -> Syntax::Node?,
    ) : Bool
      crystal_version == @value
    end
  end

  struct PathRead < HostRead
    # `""` is `DefMap::PROGRAM`. A name, not a numeric `TypeId`, so an
    # earlier type declaration does not invalidate the read.
    getter scope_name : String
    getter text : String
    getter digest : UInt64

    def initialize(@scope_name : String, @text : String, @digest : UInt64)
    end

    def question : String
      "P\0#{@scope_name}\0#{@text}"
    end

    def answer : UInt64
      @digest
    end

    def matches?(
      def_map : DefMap,
      flags : Set(String),
      crystal_version : String?,
      node_loader : Site -> Syntax::Node?,
    ) : Bool
      scope = DeclHost.type_id_by_full_name(def_map, @scope_name)
      return false unless scope
      DeclHost.resolve_path_digest(def_map, scope, @text, node_loader) == @digest
    end
  end

  struct TypeMetaRead < HostRead
    # `""` is `DefMap::PROGRAM`.
    getter type_name : String
    getter? metaclass : Bool
    getter query : String
    getter arg : String?
    getter digest : UInt64

    def initialize(@type_name : String, @metaclass : Bool, @query : String, @arg : String?, @digest : UInt64)
    end

    def question : String
      "T\0#{@type_name}\0#{@metaclass}\0#{@query}\0#{@arg}"
    end

    def answer : UInt64
      @digest
    end

    def matches?(
      def_map : DefMap,
      flags : Set(String),
      crystal_version : String?,
      node_loader : Site -> Syntax::Node?,
    ) : Bool
      type_id = DeclHost.type_id_by_full_name(def_map, @type_name)
      return false unless type_id
      DeclTypeRef.query_digest(def_map, type_id, @metaclass, @query, @arg, node_loader) == @digest
    end
  end

  # Lightweight `TypeRef` for an unbound generic type parameter (`T` in
  # `class Box(T)`), returned by `DeclTypeRef#type_vars` and `DeclHost#resolve_path`.
  class ParamTypeRef < Macros::TypeRef
    getter name : String

    def initialize(@name : String)
    end

    def to_s(io : IO) : Nil
      io << @name
    end

    def ==(other : Macros::TypeRef) : Bool
      other.is_a?(ParamTypeRef) && other.name == @name
    end

    def call(
      method : String,
      args : Array(Macros::Value),
      named : Array(Macros::NamedV),
      block : Macros::CallBlock?,
      interp : Macros::Interpreter,
    ) : Macros::Value?
      case method
      when "name"
        Macros::MacroIdV.new(@name)
      when "union?", "nilable?"
        Macros::BoolV.new(false)
      when "union_types"
        Macros::ArrV.new([Macros::TypeNodeV.new(self).as(Macros::Value)])
      when "<", "<=", ">", ">="
        other = args.first?.as?(Macros::TypeNodeV).try(&.ref) || return nil
        if host = interp.host.as?(DeclHost)
          DeclTypeRef.compare_subtype(host, host.def_map, self, other, method)
        elsif other == self
          Macros::BoolV.new(method == "<=" || method == ">=")
        else
          nil
        end
      else
        nil
      end
    end
  end

  # Declaration-time `Macros::TypeRef` for union types (`A | B`, `T?`).
  # Reflection beyond `union?`, `union_types`, `nilable?`, `name`, `type_vars`,
  # `class`/`instance`, type-kind predicates, and `<`/`<=`/`>`/`>=` fails closed.
  class UnionTypeRef < Macros::TypeRef
    alias V = Macros::Value

    getter def_map : DefMap
    getter members : Array(Macros::TypeRef)
    getter? metaclass : Bool
    @host : DeclHost

    def initialize(@def_map : DefMap, @members : Array(Macros::TypeRef), @metaclass : Bool, @host : DeclHost)
    end

    def write_to_s(io : IO, *, skip_union_parens : Bool = false) : Nil
      if @metaclass
        io << '('
        @members.each_with_index do |m, i|
          io << " | " if i > 0
          m.to_s(io)
        end
        io << ").class"
      else
        io << '(' unless skip_union_parens
        @members.each_with_index do |m, i|
          io << " | " if i > 0
          m.to_s(io)
        end
        io << ')' unless skip_union_parens
      end
    end

    def to_s(io : IO) : Nil
      write_to_s(io)
    end

    def ==(other : Macros::TypeRef) : Bool
      return false unless other.is_a?(UnionTypeRef) && other.metaclass? == @metaclass &&
                          other.members.size == @members.size
      @members.size.times do |i|
        return false unless other.members[i] == @members[i]
      end
      true
    end

    def call(
      method : String,
      args : Array(V),
      named : Array(Macros::NamedV),
      block : Macros::CallBlock?,
      interp : Macros::Interpreter,
    ) : V?
      host = interp.host.as?(DeclHost) || @host
      case method
      when "name"
        Macros::MacroIdV.new(to_s)
      when "union?"
        Macros::BoolV.new(!@metaclass)
      when "nilable?"
        return Macros::BoolV.new(false) if @metaclass
        if @members.any? { |m| m.is_a?(DeclTypeRef) && !m.metaclass? && m.type_args.nil? && @def_map[m.id].full_name == "Nil" }
          return Macros::BoolV.new(true)
        end
        @members.each do |m|
          next unless m.is_a?(DeclTypeRef) && !m.metaclass? && m.type_args.nil?
          val = DeclTypeRef.nilable?(@def_map, m.id, false)
          host.reads << TypeMetaRead.new(@def_map[m.id].full_name, false, "nilable?", nil, DeclTypeRef.digest_bool(@def_map, m.id, "nilable?", val))
          return Macros::BoolV.new(true) if val
        end
        Macros::BoolV.new(false)
      when "union_types"
        if @metaclass
          Macros::ArrV.new([Macros::TypeNodeV.new(self).as(V)])
        else
          Macros::ArrV.new(@members.map { |m| Macros::TypeNodeV.new(m).as(V) })
        end
      when "type_vars"
        Macros::ArrV.new([] of V)
      when "class"
        Macros::TypeNodeV.new(@metaclass ? self : UnionTypeRef.new(@def_map, @members, true, host))
      when "instance"
        Macros::TypeNodeV.new(@metaclass ? UnionTypeRef.new(@def_map, @members, false, host) : self)
      when "class?", "struct?", "module?", "enum?", "abstract?", "private?", "generic?"
        Macros::BoolV.new(false)
      when "<", "<=", ">", ">="
        other = args.first?.as?(Macros::TypeNodeV).try(&.ref) || return nil
        DeclTypeRef.compare_subtype(host, @def_map, self, other, method)
      else
        nil
      end
    end
  end

  # Declaration-time `Macros::TypeRef` operating directly over an in-progress
  # `DefMap` (without a `Types::TypeTable`). Records every reflection query
  # into `@host.reads` for expansion cache validation.
  class DeclTypeRef < Macros::TypeRef
    alias V = Macros::Value

    # TypeNode methods intentionally kept fail-closed at declaration time
    # (they depend on post-semantic instance/class variable inference).
    # Tracked by `tools/macros/parity/api_matrix.py`.
    UNSUPPORTED_TYPE_NODE_METHODS = Set{
      "class_vars",
      "has_inner_pointers?",
      "instance_vars",
    }

    getter def_map : DefMap
    getter id : TypeId
    getter? metaclass : Bool
    getter type_args : Array(Macros::TypeRef)?
    @host : DeclHost

    def initialize(@def_map : DefMap, @id : TypeId, @metaclass : Bool, @host : DeclHost, @type_args : Array(Macros::TypeRef)? = nil)
    end

    def write_to_s(io : IO, *, skip_union_parens : Bool = false) : Nil
      if args = @type_args
        io << @def_map[@id].full_name << '('
        args.each_with_index do |arg, i|
          io << ", " if i > 0
          case arg
          when UnionTypeRef
            arg.write_to_s(io, skip_union_parens: true)
          when DeclTypeRef
            arg.write_to_s(io, skip_union_parens: true)
          else
            arg.to_s(io)
          end
        end
        io << ')'
        io << ".class" if @metaclass
      else
        DeclTypeRef.write_type_name(@def_map, @id, @metaclass, true, io)
      end
    end

    def to_s(io : IO) : Nil
      write_to_s(io)
    end

    def ==(other : Macros::TypeRef) : Bool
      return false unless other.is_a?(DeclTypeRef) && other.id == @id && other.metaclass? == @metaclass
      a, b = @type_args, other.type_args
      return a.nil? && b.nil? if a.nil? || b.nil?
      return false unless a.size == b.size
      a.size.times do |i|
        return false unless a[i] == b[i]
      end
      true
    end

    def call(
      method : String,
      args : Array(V),
      named : Array(Macros::NamedV),
      block : Macros::CallBlock?,
      interp : Macros::Interpreter,
    ) : V?
      host = interp.host.as?(DeclHost) || @host
      case method
      when "name"
        generic_args = named_bool(named, "generic_args", default: true)
        if @type_args
          Macros::MacroIdV.new(@metaclass || generic_args ? to_s : @def_map[@id].full_name)
        else
          res = DeclTypeRef.type_name(@def_map, @id, @metaclass, generic_args)
          record(host, "name", generic_args ? "true" : "false", DeclTypeRef.digest_string(@def_map, @id, "name", res))
          Macros::MacroIdV.new(res)
        end
      when "<", "<=", ">", ">="
        other = args.first?.as?(Macros::TypeNodeV).try(&.ref) || return nil
        DeclTypeRef.compare_subtype(host, @def_map, self, other, method)
      when "type_vars"
        if @metaclass
          Macros::ArrV.new([] of V)
        elsif ta = @type_args
          Macros::ArrV.new(ta.map { |a| Macros::TypeNodeV.new(a).as(V) })
        else
          params = @def_map[@id].type_params
          record(host, "type_vars", nil, DeclTypeRef.digest_strings(@def_map, @id, "type_vars", params))
          Macros::ArrV.new(params.map { |p| Macros::MacroIdV.new(p).as(V) })
        end
      when "instance"
        if @type_args
          Macros::TypeNodeV.new(DeclTypeRef.new(@def_map, @id, false, host, @type_args))
        else
          record(host, "instance", nil, DeclTypeRef.digest_bool(@def_map, @id, "instance", @metaclass))
          tref(host, @id, metaclass: false)
        end
      when "class"
        if @type_args
          Macros::TypeNodeV.new(DeclTypeRef.new(@def_map, @id, true, host, @type_args))
        else
          record(host, "class", nil, DeclTypeRef.digest_bool(@def_map, @id, "class", @metaclass))
          tref(host, @id, metaclass: true)
        end
      when "union?"
        Macros::BoolV.new(false)
      when "union_types"
        Macros::ArrV.new([Macros::TypeNodeV.new(self).as(V)])
      when "nilable?"
        return Macros::BoolV.new(false) if @metaclass || @type_args
        val = DeclTypeRef.nilable?(@def_map, @id, false)
        record(host, "nilable?", nil, DeclTypeRef.digest_bool(@def_map, @id, "nilable?", val))
        Macros::BoolV.new(val)
      when "abstract?"
        val = @def_map.abstract?(@id)
        record(host, "abstract?", nil, DeclTypeRef.digest_bool(@def_map, @id, "abstract?", val))
        Macros::BoolV.new(val)
      when "class?", "struct?", "module?", "enum?"
        val = DeclTypeRef.kind_match?(@def_map, @id, method)
        record(host, method, nil, DeclTypeRef.digest_bool(@def_map, @id, method, val))
        Macros::BoolV.new(val)
      when "private?"
        val = @def_map[@id].private_type?
        record(host, "private?", nil, DeclTypeRef.digest_bool(@def_map, @id, "private?", val))
        Macros::BoolV.new(val)
      when "generic?"
        val = !@def_map[@id].type_params.empty?
        record(host, "generic?", nil, DeclTypeRef.digest_bool(@def_map, @id, "generic?", val))
        Macros::BoolV.new(val)
      when "superclass"
        return nil if @type_args
        sup = @def_map.superclass(@id)
        record(host, "superclass", nil, DeclTypeRef.digest_type_id_opt(@def_map, @id, "superclass", sup))
        sup ? tref(host, sup) : Macros::NilV.new
      when "ancestors"
        return nil if @type_args
        ancs = @def_map.ancestors(@id).reject { |a| a == @id }
        record(host, "ancestors", nil, DeclTypeRef.digest_type_ids(@def_map, @id, "ancestors", ancs))
        Macros::ArrV.new(ancs.map { |a| tref(host, a).as(V) })
      when "has_method?"
        name = name_arg(args.first?) || return nil
        val = !DeclTypeRef.member_sites(@def_map, @id, @metaclass, name, method: true).empty?
        record(host, "has_method?", name, DeclTypeRef.digest_bool(@def_map, @id, "has_method?", val))
        Macros::BoolV.new(val)
      when "has_constant?"
        name = name_arg(args.first?) || return nil
        val = DeclTypeRef.has_constant?(@def_map, @id, @metaclass, name)
        record(host, "has_constant?", name, DeclTypeRef.digest_bool(@def_map, @id, "has_constant?", val))
        Macros::BoolV.new(val)
      when "methods", "all_methods"
        all = method == "all_methods"
        entries = DeclTypeRef.method_entries(@def_map, @id, @metaclass, all, host.node_loader)
        record(host, method, nil, DeclTypeRef.digest_method_entries(@def_map, @id, method, entries))
        Macros::ArrV.new(entries.compact_map { |(_, n)| n ? Macros::NodeV.new(n, "Def").as(V) : nil })
      when "constants"
        names = DeclTypeRef.constant_names(@def_map, @id)
        record(host, "constants", nil, DeclTypeRef.digest_strings(@def_map, @id, "constants", names))
        Macros::ArrV.new(names.map { |n| Macros::MacroIdV.new(n).as(V) })
      when "constant"
        name = name_arg(args.first?) || return nil
        val, digest = DeclTypeRef.resolve_direct_constant(@def_map, @id, name, host.node_loader, host)
        record(host, "constant", name, digest)
        case val
        when Macros::Value then val
        when Syntax::Node  then interp.convert(val)
        else                    Macros::NilV.new
        end
      when "subclasses", "all_subclasses"
        return nil if @type_args
        ids = DeclTypeRef.subclass_ids(@def_map, @id, all: method == "all_subclasses")
        record(host, method, nil, DeclTypeRef.digest_type_ids(@def_map, @id, method, ids))
        Macros::ArrV.new(ids.map { |s| tref(host, s).as(V) })
      when "includers", "all_includers"
        return nil if @type_args
        ids = DeclTypeRef.includer_ids(@def_map, @id, all: method == "all_includers")
        record(host, method, nil, DeclTypeRef.digest_type_ids(@def_map, @id, method, ids))
        Macros::ArrV.new(ids.map { |s| tref(host, s).as(V) })
      when "annotation"
        t = type_arg(args.first?)
        return nil unless t && t.type_args.nil?
        nodes = DeclTypeRef.annotation_nodes(@def_map, @id, t.id)
        record(host, "annotation", @def_map[t.id].full_name, DeclTypeRef.digest_annotation_opt(@def_map, @id, t.id, nodes.first?))
        (a = nodes.first?) ? Macros::NodeV.new(a, "Annotation") : Macros::NilV.new
      when "annotations"
        match_id = if a = args.first?
                     t = type_arg(a)
                     return nil unless t && t.type_args.nil?
                     t.id
                   end
        nodes = DeclTypeRef.annotation_nodes(@def_map, @id, match_id)
        record(host, "annotations", match_id.try { |id| @def_map[id].full_name }, DeclTypeRef.digest_annotations(@def_map, @id, match_id, nodes))
        Macros::ArrV.new(nodes.map { |a| Macros::NodeV.new(a, "Annotation").as(V) })
      else
        return nil if UNSUPPORTED_TYPE_NODE_METHODS.includes?(method)
        nil
      end
    end

    private def record(host : DeclHost, query : String, arg : String?, digest : UInt64) : Nil
      host.reads << TypeMetaRead.new(@def_map[@id].full_name, @metaclass, query, arg, digest)
    end

    private def tref(host : DeclHost, id : TypeId, *, metaclass : Bool = false) : V
      Macros::TypeNodeV.new(DeclTypeRef.new(@def_map, id, metaclass, host))
    end

    private def named_bool(named : Array(Macros::NamedV), name : String, default : Bool) : Bool
      e = named.find(&.name.== name) || return default
      e.value.truthy?
    end

    private def type_arg(v : V?) : DeclTypeRef?
      v.is_a?(Macros::TypeNodeV) ? v.ref.as?(DeclTypeRef) : nil
    end

    private def name_arg(v : V?) : String?
      case v
      when Macros::SymV     then v.name
      when Macros::StrV     then v.value
      when Macros::MacroIdV then v.text
      end
    end

    # -- shared stateless query helpers (used by both `call` and `TypeMetaRead`) --

    def self.write_type_name(def_map : DefMap, id : TypeId, metaclass : Bool, generic_args : Bool, io : IO) : Nil
      if id == DefMap::PROGRAM
        io << "main"
      else
        info = def_map[id]
        io << info.full_name
        if generic_args && !info.type_params.empty?
          io << '('
          info.type_params.join(io, ", ")
          io << ')'
        end
      end
      io << ".class" if metaclass
    end

    def self.type_name(def_map : DefMap, id : TypeId, metaclass : Bool, generic_args : Bool) : String
      String.build { |io| write_type_name(def_map, id, metaclass, generic_args, io) }
    end

    # -1 self < other, 0 equal, 1 self > other, 2 unrelated.
    def self.subtype_order(def_map : DefMap, a : TypeId, b : TypeId) : Int32
      if a == b
        0
      elsif def_map.ancestors(a).includes?(b)
        -1
      elsif def_map.ancestors(b).includes?(a)
        1
      else
        2
      end
    end

    def self.nilable?(def_map : DefMap, id : TypeId, metaclass : Bool) : Bool
      return false if metaclass
      if def_map[id].kind.alias?
        expanded = DeclTypeExpr.expand_alias(def_map, id)
        return expanded ? expanded.nilable?(def_map) : false
      end
      nil_id = def_map.program.types["Nil"]? || return false
      id == nil_id || def_map.ancestors(nil_id).includes?(id)
    end

    def self.compare_subtype(
      host : DeclHost,
      def_map : DefMap,
      lhs : Macros::TypeRef,
      rhs : Macros::TypeRef,
      method : String,
    ) : Macros::BoolV?
      case method
      when "<"
        return Macros::BoolV.new(false) if lhs == rhs
        imp = implements?(host, def_map, lhs, rhs)
        imp.nil? ? nil : Macros::BoolV.new(imp)
      when "<="
        imp = implements?(host, def_map, lhs, rhs)
        imp.nil? ? nil : Macros::BoolV.new(imp)
      when ">"
        return Macros::BoolV.new(false) if lhs == rhs
        imp = implements?(host, def_map, rhs, lhs)
        imp.nil? ? nil : Macros::BoolV.new(imp)
      when ">="
        imp = implements?(host, def_map, rhs, lhs)
        imp.nil? ? nil : Macros::BoolV.new(imp)
      else
        nil
      end
    end

    def self.implements?(
      host : DeclHost,
      def_map : DefMap,
      sub : Macros::TypeRef,
      sup : Macros::TypeRef,
    ) : Bool?
      return true if sub == sup

      sub_meta = metaclass_ref?(sub)
      sup_meta = metaclass_ref?(sup)
      if sub_meta || sup_meta
        if sub.is_a?(DeclTypeRef) && sup.is_a?(DeclTypeRef) &&
           sub.metaclass? == sup.metaclass? && sub.type_args.nil? && sup.type_args.nil?
          ord = subtype_order(def_map, sub.id, sup.id)
          host.reads << TypeMetaRead.new(def_map[sub.id].full_name, sub.metaclass?, "subtype_order", def_map[sup.id].full_name, digest_subtype_order(def_map, sub.id, sup.id, ord))
          return ord == -1 || ord == 0
        end
        return nil
      end

      if sub.is_a?(UnionTypeRef)
        sub.members.each do |m|
          r = implements?(host, def_map, m, sup)
          return nil if r.nil?
          return false unless r
        end
        return true
      end

      if sup.is_a?(UnionTypeRef)
        saw_nil = false
        sup.members.each do |m|
          r = implements?(host, def_map, sub, m)
          return true if r == true
          saw_nil = true if r.nil?
        end
        return saw_nil ? nil : false
      end

      if sub.is_a?(DeclTypeRef) && sup.is_a?(DeclTypeRef)
        if sup.type_args.nil?
          return true if sub.id == sup.id
          ord = subtype_order(def_map, sub.id, sup.id)
          host.reads << TypeMetaRead.new(def_map[sub.id].full_name, false, "subtype_order", def_map[sup.id].full_name, digest_subtype_order(def_map, sub.id, sup.id, ord))
          return ord == -1 || ord == 0
        else
          if sub.id == sup.id
            return false if sub.type_args.nil?
            return sub == sup
          end
          ord = subtype_order(def_map, sub.id, sup.id)
          host.reads << TypeMetaRead.new(def_map[sub.id].full_name, false, "subtype_order", def_map[sup.id].full_name, digest_subtype_order(def_map, sub.id, sup.id, ord))
          return ord == -1 ? nil : false
        end
      end

      nil
    end

    private def self.metaclass_ref?(ref : Macros::TypeRef) : Bool
      case ref
      when DeclTypeRef  then ref.metaclass?
      when UnionTypeRef then ref.metaclass?
      else                   false
      end
    end

    def self.kind_match?(def_map : DefMap, id : TypeId, query : String) : Bool
      kind = def_map[id].kind
      case query
      when "class?"  then kind.class?
      when "struct?" then kind.struct?
      when "module?" then kind.module?
      when "enum?"   then kind.enum?
      else                false
      end
    end

    def self.member_sites(def_map : DefMap, id : TypeId, metaclass : Bool, name : String, *, method : Bool) : Array(Site)
      if method
        if metaclass
          class_method_named(def_map, id, name)
        else
          select_defs(def_map.lookup_member(id, name))
        end
      else
        def_map.lookup_member(id, name).select(&.item.kind.constant?)
      end
    end

    # Crystal 1.22.2: `Type#methods` / `#all_methods` / `#has_method?` see
    # defs only (macros live in a separate table). On a metaclass, `extend M`
    # contributes `M`'s instance methods to `all_methods` and `has_method?`.
    # `methods` stays the metaclass's own `def self.` defs. `include` does
    # not add class methods.
    def self.method_sites(def_map : DefMap, id : TypeId, metaclass : Bool, *, all : Bool) : Array(Site)
      sites = [] of Site
      ids = if !all
              [id]
            elsif metaclass
              def_map.superclass_chain(id)
            else
              def_map.ancestors(id)
            end
      ids.each do |tid|
        collect_direct_methods(def_map, tid, metaclass, sites)
        if metaclass && all
          def_map.extends(tid).reverse_each do |ext|
            def_map.ancestors(ext).each do |aid|
              collect_direct_methods(def_map, aid, false, sites)
            end
          end
        end
      end
      sites.uniq { |s| {s.file.value, s.item.range.start, s.item.name, s.item.expansion, s.item.fact_key} }
    end

    def self.method_entries(
      def_map : DefMap,
      id : TypeId,
      metaclass : Bool,
      all : Bool,
      node_loader : Site -> Syntax::Node?,
    ) : Array({Site, Syntax::Node?})
      method_sites(def_map, id, metaclass, all: all).map do |s|
        node = node_loader.call(s)
        def_map.record_reflected_def(s, node) if node
        {s, node}
      end
    end

    def self.constant_sites(def_map : DefMap, id : TypeId) : Array(Site)
      sites = [] of Site
      def_map[id].members.each_value do |ss|
        ss.each { |s| sites << s if s.item.kind.constant? }
      end
      sites
    end

    # Constant values (`X = 1`) and nested types (`class Bar`, `module Baz`,
    # `struct`, `enum`, `alias`). Value names keep member order; type names
    # not already present follow `types` insertion order.
    def self.constant_names(def_map : DefMap, id : TypeId) : Array(String)
      names = constant_sites(def_map, id).map(&.item.name).uniq
      def_map[id].types.each_key do |key|
        names << key unless names.includes?(key)
      end
      names
    end

    # Crystal 1.22.2: `Type#has_constant?` is `type.types.has_key?` — the
    # type's own constants and nested types, not inherited ones.
    def self.has_constant?(def_map : DefMap, id : TypeId, metaclass : Bool, name : String) : Bool
      def_map[id].members[name]?.try(&.any?(&.item.kind.constant?)) || def_map[id].types.has_key?(name)
    end

    # `def self.` along the superclass chain, plus instance methods of each
    # `extend` (including methods that module includes). Nearest first.
    private def self.class_method_named(def_map : DefMap, id : TypeId, name : String) : Array(Site)
      def_map.lookup_class_member(id, name).compact_map { |(s, _)| s if s.item.kind.def? }
    end

    private def self.collect_direct_methods(def_map : DefMap, id : TypeId, metaclass : Bool, sites : Array(Site)) : Nil
      def_map[id].members.each do |k, ss|
        next unless metaclass ? k.starts_with?("self.") : !k.starts_with?("self.")
        ss.each { |s| sites << s if s.item.kind.def? }
      end
    end

    private def self.select_defs(sites : Array(Site)) : Array(Site)
      sites.select(&.item.kind.def?)
    end

    def self.constant_value_node(node : Syntax::Node) : Syntax::Node?
      node.field(Syntax::Field::Value) ||
        node.field(Syntax::Field::Rhs) ||
        node.named_children.reject(&.kind.constant?).last?
    end

    def self.constant_value(
      def_map : DefMap,
      id : TypeId,
      name : String,
      node_loader : Site -> Syntax::Node?,
    ) : Syntax::Node?
      site = constant_sites(def_map, id).find { |s| s.item.name == name } || return nil
      node = node_loader.call(site) || return nil
      constant_value_node(node)
    end

    def self.subclass_ids(def_map : DefMap, id : TypeId, *, all : Bool) : Array(TypeId)
      result = [] of TypeId
      seen = Set{id}
      queue = [id]
      while cur = queue.shift?
        def_map.subtypes(cur).each do |s|
          next unless def_map.superclass(s) == cur && seen.add?(s)
          result << s
          queue << s if all
        end
      end
      result
    end

    def self.includer_ids(def_map : DefMap, id : TypeId, *, all : Bool) : Array(TypeId)
      return [] of TypeId unless def_map[id].kind.module?
      if all
        def_map.descendants(id)
      else
        def_map.subtypes(id).select { |s| def_map.includes(s).includes?(id) }
      end
    end

    def self.annotation_nodes(
      def_map : DefMap,
      id : TypeId,
      match_id : TypeId?,
    ) : Array(Syntax::Node)
      nodes = [] of Syntax::Node
      def_map[id].sites.each do |site|
        site.item.annotations.each do |text|
          entry = Syntax::AnnotationCache.get(text) || next
          if match_id.nil? || ((name = entry.const_name) && DeclHost.resolve_type(def_map, name, id) == match_id)
            nodes << entry.node
          end
        end
      end
      nodes
    end

    # -- deterministic digests for `TypeMetaRead` validation --

    def self.digest_bool(def_map : DefMap, id : TypeId, query : String, val : Bool) : UInt64
      StableHash.hash("#{query}\0#{def_map[id].full_name}\0#{val}")
    end

    def self.digest_string(def_map : DefMap, id : TypeId, query : String, val : String) : UInt64
      StableHash.hash("#{query}\0#{def_map[id].full_name}\0#{val}")
    end

    def self.digest_strings(def_map : DefMap, id : TypeId, query : String, vals : Array(String)) : UInt64
      StableHash.build do |io|
        io << query << '\0' << def_map[id].full_name << '\0' << vals.size
        vals.each { |v| io << '\0' << v }
      end
    end

    def self.digest_subtype_order(def_map : DefMap, id : TypeId, other_id : TypeId, ord : Int32) : UInt64
      StableHash.hash("subtype_order\0#{def_map[id].full_name}\0#{def_map[other_id].full_name}\0#{ord}")
    end

    def self.digest_type_id_opt(def_map : DefMap, id : TypeId, query : String, target : TypeId?) : UInt64
      if target
        StableHash.build do |io|
          io << query << '\0' << def_map[id].full_name << '\0' << def_map[target].full_name << '\0'
          def_map[target].type_params.join(io, ',')
        end
      else
        StableHash.build { |io| io << query << '\0' << def_map[id].full_name << "\0nil" }
      end
    end

    def self.digest_type_ids(def_map : DefMap, id : TypeId, query : String, targets : Array(TypeId)) : UInt64
      StableHash.build do |io|
        io << query << '\0' << def_map[id].full_name << '\0' << targets.size
        targets.each do |t|
          io << '\0' << def_map[t].full_name << ':'
          def_map[t].type_params.join(io, ',')
        end
      end
    end

    def self.digest_method_entries(
      def_map : DefMap,
      id : TypeId,
      query : String,
      entries : Array({Site, Syntax::Node?}),
    ) : UInt64
      StableHash.build do |io|
        io << query << '\0' << def_map[id].full_name << '\0' << entries.size
        entries.each do |(site, node)|
          io << '\0' << site.item.name << '\0'
          site.item.signature.to_s(io)
          io << '\0' << site.item.visibility << '\0'
          io << node.text if node
        end
      end
    end

    def self.digest_node_opt(def_map : DefMap, id : TypeId, query : String, node : Syntax::Node?) : UInt64
      if node
        StableHash.hash("#{query}\0#{def_map[id].full_name}\0some\0#{node.text}")
      else
        StableHash.hash("#{query}\0#{def_map[id].full_name}\0nil")
      end
    end

    def self.resolve_direct_constant(
      def_map : DefMap,
      id : TypeId,
      name : String,
      node_loader : Site -> Syntax::Node?,
      host : DeclHost?,
    ) : {Macros::Value | Syntax::Node | Nil, UInt64}
      if site = def_map.direct_constant_site(id, name)
        if committed = def_map.constant_values[{id, name}]?
          digest = StableHash.hash("constant\0#{def_map[id].full_name}\0val\0#{name}\0#{Macros.value_digest(committed)}")
          val = host ? host.stage_constant_value(id, name, committed).as(Macros::Value | Syntax::Node | Nil) : nil
          {val, digest}
        else
          raw = node_loader.call(site)
          val_node = raw ? constant_value_node(raw) : nil
          digest = digest_node_opt(def_map, id, "constant", val_node)
          val = val_node && host ? host.stage_constant_node(id, name, site, val_node).as(Macros::Value | Syntax::Node | Nil) : nil
          {val, digest}
        end
      elsif child = def_map[id].types[name]?
        digest = StableHash.hash("constant\0#{def_map[id].full_name}\0type\0#{name}\0#{def_map[child].full_name}\0#{def_map[child].type_params.join(",")}")
        val = host ? Macros::TypeNodeV.new(DeclTypeRef.new(def_map, child, false, host)).as(Macros::Value | Syntax::Node | Nil) : nil
        {val, digest}
      else
        {nil, digest_node_opt(def_map, id, "constant", nil)}
      end
    end

    # Value-constant digests distinguish committed macro container values,
    # unmutated CST literals, nested types, and missing entries.
    def self.digest_constant(
      def_map : DefMap,
      id : TypeId,
      name : String,
      node_loader : Site -> Syntax::Node?,
    ) : UInt64
      _, digest = resolve_direct_constant(def_map, id, name, node_loader, nil)
      digest
    end

    def self.digest_annotation_opt(def_map : DefMap, id : TypeId, match_id : TypeId, node : Syntax::Node?) : UInt64
      if node
        StableHash.hash("annotation\0#{def_map[id].full_name}\0#{def_map[match_id].full_name}\0some\0#{node.text}")
      else
        StableHash.hash("annotation\0#{def_map[id].full_name}\0#{def_map[match_id].full_name}\0nil")
      end
    end

    def self.digest_annotations(def_map : DefMap, id : TypeId, match_id : TypeId?, nodes : Array(Syntax::Node)) : UInt64
      StableHash.build do |io|
        io << "annotations\0" << def_map[id].full_name << '\0'
        io << (match_id ? def_map[match_id].full_name : "*") << '\0' << nodes.size
        nodes.each { |n| io << '\0' << n.text }
      end
    end

    # Re-evaluates a recorded `TypeMetaRead` query against *def_map* and
    # returns its deterministic digest (or nil if an argument is out of bounds).
    def self.query_digest(
      def_map : DefMap,
      type_id : TypeId,
      metaclass : Bool,
      query : String,
      arg : String?,
      node_loader : Site -> Syntax::Node?,
    ) : UInt64?
      case query
      when "name"
        generic_args = arg != "false"
        digest_string(def_map, type_id, "name", type_name(def_map, type_id, metaclass, generic_args))
      when "to_s"
        digest_string(def_map, type_id, "to_s", type_name(def_map, type_id, metaclass, true))
      when "subtype_order"
        other_name = arg || return nil
        other_id = DeclHost.type_id_by_full_name(def_map, other_name)
        return nil unless other_id
        digest_subtype_order(def_map, type_id, other_id, subtype_order(def_map, type_id, other_id))
      when "type_vars"
        digest_strings(def_map, type_id, "type_vars", def_map[type_id].type_params)
      when "instance", "class"
        digest_bool(def_map, type_id, query, metaclass)
      when "abstract?"
        digest_bool(def_map, type_id, "abstract?", def_map.abstract?(type_id))
      when "nilable?"
        digest_bool(def_map, type_id, "nilable?", nilable?(def_map, type_id, metaclass))
      when "class?", "struct?", "module?", "enum?"
        digest_bool(def_map, type_id, query, kind_match?(def_map, type_id, query))
      when "private?"
        digest_bool(def_map, type_id, "private?", def_map[type_id].private_type?)
      when "generic?"
        digest_bool(def_map, type_id, "generic?", !def_map[type_id].type_params.empty?)
      when "superclass"
        digest_type_id_opt(def_map, type_id, "superclass", def_map.superclass(type_id))
      when "ancestors"
        digest_type_ids(def_map, type_id, "ancestors", def_map.ancestors(type_id).reject { |a| a == type_id })
      when "has_method?"
        name = arg || return nil
        digest_bool(def_map, type_id, "has_method?", !member_sites(def_map, type_id, metaclass, name, method: true).empty?)
      when "has_constant?"
        name = arg || return nil
        digest_bool(def_map, type_id, "has_constant?", has_constant?(def_map, type_id, metaclass, name))
      when "methods", "all_methods"
        entries = method_entries(def_map, type_id, metaclass, query == "all_methods", node_loader)
        digest_method_entries(def_map, type_id, query, entries)
      when "constants"
        digest_strings(def_map, type_id, "constants", constant_names(def_map, type_id))
      when "constant"
        name = arg || return nil
        digest_constant(def_map, type_id, name, node_loader)
      when "subclasses", "all_subclasses"
        digest_type_ids(def_map, type_id, query, subclass_ids(def_map, type_id, all: query == "all_subclasses"))
      when "includers", "all_includers"
        digest_type_ids(def_map, type_id, query, includer_ids(def_map, type_id, all: query == "all_includers"))
      when "annotation"
        ann_name = arg || return nil
        match_id = DeclHost.type_id_by_full_name(def_map, ann_name)
        return nil unless match_id
        def_map.annotation_digest_cache[{type_id, match_id}] ||= begin
          nodes = annotation_nodes(def_map, type_id, match_id)
          digest_annotation_opt(def_map, type_id, match_id, nodes.first?)
        end
      when "annotations"
        match_id = if a = arg
                     DeclHost.type_id_by_full_name(def_map, a) || return nil
                   end
        nodes = annotation_nodes(def_map, type_id, match_id)
        digest_annotations(def_map, type_id, match_id, nodes)
      else
        nil
      end
    end
  end

  # Declaration-time `Macros::Host` backed by an in-progress `DefMap`.
  # Records every flag, version, path, and type-metadata read into `#reads`
  # so cached expansions can be validated via `DeclHost.validate_reads?`.
  class DeclHost < Macros::Host
    getter def_map : DefMap
    getter scope : TypeId
    getter file : FileId
    getter flags : Set(String)
    getter reads = [] of HostRead
    getter node_loader : Site -> Syntax::Node?
    getter file_path : FileId -> String?
    @staged_constants = {} of {TypeId, String} => {Macros::Value, UInt64}

    def initialize(
      @def_map : DefMap,
      @scope : TypeId,
      @file : FileId,
      @flags : Set(String) = Set(String).new,
      @crystal_version : String? = nil,
      @node_loader : Site -> Syntax::Node? = ->(_s : Site) { nil.as(Syntax::Node?) },
      @file_path : FileId -> String? = ->(_f : FileId) { nil.as(String?) },
    )
    end

    def self.container_syntax_node?(node : Syntax::Node) : Bool
      case node.kind
      when .array_node?, .tuple_node?, .hash_node?, .named_tuple?
        true
      when .begin?
        children = node.named_children
        children.size == 1 && container_syntax_node?(children[0])
      else
        false
      end
    end

    def stage_constant_value(owner : TypeId, name : String, committed : Macros::Value) : Macros::Value
      key = {owner, name}
      if existing = @staged_constants[key]?
        return existing[0]
      end
      init_digest = Macros.value_digest(committed)
      copy = committed.deep_clone
      @staged_constants[key] = {copy, init_digest}
      copy
    end

    def stage_constant_node(owner : TypeId, name : String, site : Site, val_node : Syntax::Node) : Macros::Value
      key = {owner, name}
      if existing = @staged_constants[key]?
        return existing[0]
      end
      file = @file_path.call(site.file) || ""
      line = val_node.lines[0].to_i + 1
      converted = Macros::Converter.new(self, file, line).convert(val_node)
      if DeclHost.container_syntax_node?(val_node) && converted.mutable_container?
        init_digest = Macros.value_digest(converted)
        @staged_constants[key] = {converted, init_digest}
      end
      converted
    end

    def mutated_constants? : Bool
      @staged_constants.any? do |_, (working, init_digest)|
        Macros.value_digest(working) != init_digest
      end
    end

    # Atomically commits all mutated staged constants to `@def_map.constant_values`.
    # Computes all digests before writing so a cyclic value fails closed cleanly.
    # When *pinned_trees* is provided, records the `Syntax::Tree#object_id` of
    # any `NodeV` stored in a committed value so those trees are not disposed.
    def commit_constants(pinned_trees : Set(UInt64)? = nil) : Bool
      return false if @staged_constants.empty?
      changed = [] of { {TypeId, String}, Macros::Value }
      @staged_constants.each do |key, (working, init_digest)|
        if Macros.value_digest(working) != init_digest
          changed << {key, working}
        end
      end
      return false if changed.empty?
      changed.each do |key, working|
        @def_map.constant_values[key] = working
        Macros.collect_node_trees(working, pinned_trees) if pinned_trees
      end
      true
    end

    def at_type : Macros::Value?
      record_type_string(@scope, false)
      Macros::TypeNodeV.new(DeclTypeRef.new(@def_map, @scope, false, self))
    end

    def at_top_level : Macros::Value?
      record_type_string(DefMap::PROGRAM, false)
      Macros::TypeNodeV.new(DeclTypeRef.new(@def_map, DefMap::PROGRAM, false, self))
    end

    # `{{@type}}` / `{{@top_level}}` never call a method, so they would
    # otherwise leave `#reads` empty and look reflection-free.
    private def record_type_string(id : TypeId, metaclass : Bool) : Nil
      shown = DeclTypeRef.type_name(@def_map, id, metaclass, true)
      @reads << TypeMetaRead.new(@def_map[id].full_name, metaclass, "to_s", nil, DeclTypeRef.digest_string(@def_map, id, "to_s", shown))
    end

    def flag?(name : String) : Bool?
      val = @flags.includes?(name)
      @reads << FlagRead.new(name, val)
      val
    end

    def crystal_version : String?
      @reads << VersionRead.new(@crystal_version)
      @crystal_version
    end

    def resolve_path(text : String) : Macros::TypeRef | Macros::Value | Syntax::Node | Nil
      result, digest = DeclHost.resolve_path_internal(@def_map, @scope, text, @node_loader, self)
      @reads << PathRead.new(@def_map[@scope].full_name, text, digest)
      result
    end

    # `""` is the program. Walks `types` directly so an alias stays the alias
    # (`lookup_path` would follow it).
    def self.type_id_by_full_name(def_map : DefMap, full_name : String) : TypeId?
      return DefMap::PROGRAM if full_name.empty?
      cur : TypeId = DefMap::PROGRAM
      full_name.split("::") do |seg|
        return nil if seg.empty?
        nxt = def_map[cur].types[seg]?
        return nil unless nxt
        cur = nxt
      end
      cur
    end

    # Resolves a single non-metaclass named type path from *scope* in *def_map*,
    # rejecting nilable, pointer, metaclass, union, and other composite syntax
    # (including aliases expanding to those).
    def self.resolve_type(def_map : DefMap, text : String, scope : TypeId) : TypeId?
      DeclTypeExpr.parse_named_type_id(text, def_map, scope)
    end

    # Deduplicates repeated `{question, answer}` reads logged inside macro
    # loops (e.g. resolving the same annotation type across every subclass)
    # so cache entries stay compact and `validate_reads?` validates each
    # distinct read once.
    def self.dedupe_reads(reads : Array(HostRead)) : Array(HostRead)
      return reads if reads.size <= 1
      seen = Set({String, UInt64}).new(reads.size)
      result = Array(HostRead).new(reads.size)
      reads.each do |r|
        result << r if seen.add?({r.question, r.answer})
      end
      result
    end

    # Validates all recorded *reads* against *def_map*, *flags*, *crystal_version*,
    # and *node_loader*.
    def self.validate_reads?(
      reads : Array(HostRead),
      def_map : DefMap,
      flags : Set(String),
      crystal_version : String?,
      node_loader : Site -> Syntax::Node?,
    ) : Bool
      reads.all?(&.matches?(def_map, flags, crystal_version, node_loader))
    end

    # True when every question in *fresh* was also asked in *recorded* and
    # got the same answer. Expansion is deterministic given its call text
    # and the answers it reads, so a re-expansion whose reads are covered
    # this way observed nothing the original expansion did not. A new
    # question (the edit took another branch) or a different answer (the
    # map changed after the original program point) returns false.
    def self.reads_covered?(fresh : Array(HostRead), recorded : Array(HostRead)) : Bool
      return true if fresh.empty?
      known = {} of String => UInt64
      recorded.each { |r| known[r.question] = r.answer }
      fresh.all? { |r| known[r.question]?.try(&.== r.answer) || false }
    end

    # Computes the deterministic `PathRead` digest for resolving *text* in *scope*.
    def self.resolve_path_digest(
      def_map : DefMap,
      scope : TypeId,
      text : String,
      node_loader : Site -> Syntax::Node?,
    ) : UInt64
      _, digest = resolve_path_internal(def_map, scope, text, node_loader, nil)
      digest
    end

    protected def self.resolve_path_internal(
      def_map : DefMap,
      scope : TypeId,
      text : String,
      node_loader : Site -> Syntax::Node?,
      host : DeclHost?,
    ) : {Macros::TypeRef | Macros::Value | Syntax::Node | Nil, UInt64}
      t = text.strip
      return {nil, 0_u64} if t.empty?

      # 1. An in-scope constant shadows an outer type of the same name.
      if bare_const_name?(t) && (owner = def_map.shadowing_constant_owner(t, scope))
        return resolve_constant_in(def_map, owner, t, node_loader, host) || {nil.as(Macros::TypeRef | Macros::Value | Syntax::Node | Nil), 0_u64}
      end

      # 2. Type expressions (unions, nilables, pointers, generics, metaclasses,
      #    aliases, and scope type params).
      if resolved = DeclTypeExpr.parse(t, def_map, scope)
        digest = resolved.digest(def_map)
        ref = host ? resolved.to_type_ref(def_map, host) : nil
        return {ref, digest}
      end

      # 3. Constant lookup (`A::C`, `::C`, or bare `C` walking enclosing scopes).
      if const_path?(t) && (res = resolve_constant(def_map, t, scope, node_loader, host))
        return res
      end

      {nil, 0_u64}
    end

    private def self.bare_const_name?(text : String) : Bool
      return false if text.empty? || !text[0].ascii_uppercase?
      text.each_char.all? { |c| c.alphanumeric? || c == '_' }
    end

    private def self.const_path?(text : String) : Bool
      s = text.starts_with?("::") ? text[2..] : text
      return false if s.empty?
      s.split("::").all? { |seg| bare_const_name?(seg) }
    end

    private def self.resolve_constant(
      def_map : DefMap,
      text : String,
      scope : TypeId,
      node_loader : Site -> Syntax::Node?,
      host : DeclHost?,
    ) : {Macros::TypeRef | Macros::Value | Syntax::Node | Nil, UInt64}?
      if idx = text.rindex("::")
        prefix = text[0, idx]
        name = text[idx + 2..]
        return nil if name.empty?
        owner = if prefix.empty?
                  DefMap::PROGRAM
                elsif (resolved = DeclTypeExpr.parse(prefix, def_map, scope)) &&
                      resolved.is_a?(ResolvedNamed) && !resolved.metaclass?
                  resolved.id
                else
                  def_map.lookup_path(prefix, scope)
                end
        return nil unless owner
        resolve_constant_in(def_map, owner, name, node_loader, host)
      else
        cur = scope.as(TypeId?)
        while c = cur
          if res = resolve_constant_in(def_map, c, text, node_loader, host)
            return res
          end
          cur = def_map[c].namespace
        end
        nil
      end
    end

    private def self.resolve_constant_in(
      def_map : DefMap,
      owner : TypeId,
      name : String,
      node_loader : Site -> Syntax::Node?,
      host : DeclHost?,
    ) : {Macros::TypeRef | Macros::Value | Syntax::Node | Nil, UInt64}?
      declaring_owner, site = def_map.lookup_constant_site(owner, name) || return nil
      if committed = def_map.constant_values[{declaring_owner, name}]?
        digest = StableHash.hash("CV\0#{def_map[declaring_owner].full_name}\0#{name}\0#{Macros.value_digest(committed)}")
        val = host ? host.stage_constant_value(declaring_owner, name, committed).as(Macros::TypeRef | Macros::Value | Syntax::Node | Nil) : nil
        return {val, digest}
      end
      raw = node_loader.call(site) || return nil
      val_node = DeclTypeRef.constant_value_node(raw) || return nil
      digest = StableHash.hash("C\0#{def_map[declaring_owner].full_name}\0#{name}\0#{val_node.text}")
      val = host ? host.stage_constant_node(declaring_owner, name, site, val_node).as(Macros::TypeRef | Macros::Value | Syntax::Node | Nil) : nil
      {val, digest}
    end
  end
end
