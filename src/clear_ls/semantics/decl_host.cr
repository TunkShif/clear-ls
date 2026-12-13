require "./def_map"
require "./host_read"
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

    getter def_map : DefMap
    getter id : TypeId
    getter? metaclass : Bool
    @host : DeclHost
    @ann_parser : Syntax::Parser? = nil

    def initialize(@def_map : DefMap, @id : TypeId, @metaclass : Bool, @host : DeclHost)
    end

    def to_s(io : IO) : Nil
      DeclTypeRef.write_type_name(@def_map, @id, @metaclass, true, io)
    end

    def ==(other : Macros::TypeRef) : Bool
      other.is_a?(DeclTypeRef) && other.id == @id && other.metaclass? == @metaclass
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
        res = DeclTypeRef.type_name(@def_map, @id, @metaclass, generic_args)
        record(host, "name", generic_args ? "true" : "false", DeclTypeRef.digest_string(@def_map, @id, "name", res))
        Macros::MacroIdV.new(res)
      when "<", "<=", ">", ">="
        other = type_arg(args.first?) || return nil
        ord = DeclTypeRef.subtype_order(@def_map, @id, other.id)
        record(host, "subtype_order", @def_map[other.id].full_name, DeclTypeRef.digest_subtype_order(@def_map, @id, other.id, ord))
        Macros::BoolV.new(ord != 2 && (method == "<" ? ord == -1 : method == "<=" ? ord <= 0 : method == ">" ? ord == 1 : ord >= 0))
      when "type_vars"
        params = @def_map[@id].type_params
        record(host, "type_vars", nil, DeclTypeRef.digest_strings(@def_map, @id, "type_vars", params))
        Macros::ArrV.new(params.map { |p| Macros::TypeNodeV.new(ParamTypeRef.new(p)).as(V) })
      when "instance"
        record(host, "instance", nil, DeclTypeRef.digest_bool(@def_map, @id, "instance", @metaclass))
        tref(host, @id, metaclass: false)
      when "class"
        record(host, "class", nil, DeclTypeRef.digest_bool(@def_map, @id, "class", @metaclass))
        tref(host, @id, metaclass: true)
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
        sup = @def_map.superclass(@id)
        record(host, "superclass", nil, DeclTypeRef.digest_type_id_opt(@def_map, @id, "superclass", sup))
        sup ? tref(host, sup) : Macros::NilV.new
      when "ancestors"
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
        ids = DeclTypeRef.subclass_ids(@def_map, @id, all: method == "all_subclasses")
        record(host, method, nil, DeclTypeRef.digest_type_ids(@def_map, @id, method, ids))
        Macros::ArrV.new(ids.map { |s| tref(host, s).as(V) })
      when "includers", "all_includers"
        ids = DeclTypeRef.includer_ids(@def_map, @id, all: method == "all_includers")
        record(host, method, nil, DeclTypeRef.digest_type_ids(@def_map, @id, method, ids))
        Macros::ArrV.new(ids.map { |s| tref(host, s).as(V) })
      when "annotation"
        t = type_arg(args.first?) || return nil
        parser = (@ann_parser ||= Syntax::Parser.new)
        nodes = DeclTypeRef.annotation_nodes(@def_map, @id, t.id, parser)
        record(host, "annotation", @def_map[t.id].full_name, DeclTypeRef.digest_annotation_opt(@def_map, @id, t.id, nodes.first?))
        (a = nodes.first?) ? Macros::NodeV.new(a, "Annotation") : Macros::NilV.new
      when "annotations"
        match_id = if a = args.first?
                     (t = type_arg(a)) ? t.id : return nil
                   end
        parser = (@ann_parser ||= Syntax::Parser.new)
        nodes = DeclTypeRef.annotation_nodes(@def_map, @id, match_id, parser)
        record(host, "annotations", match_id.try { |id| @def_map[id].full_name }, DeclTypeRef.digest_annotations(@def_map, @id, match_id, nodes))
        Macros::ArrV.new(nodes.map { |a| Macros::NodeV.new(a, "Annotation").as(V) })
      when "instance_vars", "class_vars"
        # Unsupported at declaration time: fail closed.
        nil
      else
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
          io << '(' << info.type_params.join(", ") << ')'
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
              superclass_chain(def_map, id)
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
      sites = [] of Site
      superclass_chain(def_map, id).each do |tid|
        if ss = def_map[tid].members["self.#{name}"]?
          ss.each { |s| sites << s if s.item.kind.def? }
        end
        def_map.extends(tid).reverse_each do |ext|
          select_defs(def_map.lookup_member(ext, name)).each { |s| sites << s }
        end
      end
      sites
    end

    private def self.superclass_chain(def_map : DefMap, id : TypeId) : Array(TypeId)
      ids = [] of TypeId
      seen = Set(TypeId).new
      cur = id.as(TypeId?)
      while cur && seen.add?(cur)
        ids << cur
        cur = def_map.superclass(cur)
      end
      ids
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
      parser : Syntax::Parser,
    ) : Array(Syntax::Node)
      nodes = [] of Syntax::Node
      def_map[id].sites.each do |site|
        site.item.annotations.each do |text|
          tree = parser.parse("@[#{text}]")
          ann = tree.root.named_children.find(&.kind.annotation_node?) || next
          nodes << ann if match_id.nil? || annotation_matches?(def_map, id, ann, match_id)
        end
      end
      nodes
    end

    private def self.annotation_matches?(def_map : DefMap, scope : TypeId, ann : Syntax::Node, match_id : TypeId) : Bool
      c = ann.named_children.find(&.kind.constant?) || return false
      DeclHost.resolve_type(def_map, c.text, scope) == match_id
    end

    # -- deterministic digests for `TypeMetaRead` validation --

    def self.digest_bool(def_map : DefMap, id : TypeId, query : String, val : Bool) : UInt64
      StableHash.hash("#{query}\0#{def_map[id].full_name}\0#{val}")
    end

    def self.digest_string(def_map : DefMap, id : TypeId, query : String, val : String) : UInt64
      StableHash.hash("#{query}\0#{def_map[id].full_name}\0#{val}")
    end

    def self.digest_strings(def_map : DefMap, id : TypeId, query : String, vals : Array(String)) : UInt64
      StableHash.hash(String.build do |io|
        io << query << '\0' << def_map[id].full_name << '\0' << vals.size
        vals.each { |v| io << '\0' << v }
      end)
    end

    def self.digest_subtype_order(def_map : DefMap, id : TypeId, other_id : TypeId, ord : Int32) : UInt64
      StableHash.hash("subtype_order\0#{def_map[id].full_name}\0#{def_map[other_id].full_name}\0#{ord}")
    end

    def self.digest_type_id_opt(def_map : DefMap, id : TypeId, query : String, target : TypeId?) : UInt64
      if target
        StableHash.hash("#{query}\0#{def_map[id].full_name}\0#{def_map[target].full_name}\0#{def_map[target].type_params.join(",")}")
      else
        StableHash.hash("#{query}\0#{def_map[id].full_name}\0nil")
      end
    end

    def self.digest_type_ids(def_map : DefMap, id : TypeId, query : String, targets : Array(TypeId)) : UInt64
      StableHash.hash(String.build do |io|
        io << query << '\0' << def_map[id].full_name << '\0' << targets.size
        targets.each { |t| io << '\0' << def_map[t].full_name << ':' << def_map[t].type_params.join(",") }
      end)
    end

    def self.digest_method_entries(
      def_map : DefMap,
      id : TypeId,
      query : String,
      entries : Array({Site, Syntax::Node?}),
    ) : UInt64
      StableHash.hash(String.build do |io|
        io << query << '\0' << def_map[id].full_name << '\0' << entries.size
        entries.each do |(site, node)|
          io << '\0' << site.item.name << '\0'
          site.item.signature.to_s(io)
          io << '\0' << site.item.visibility << '\0'
          io << (node ? node.text : "")
        end
      end)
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
          val = val_node && host ? host.stage_constant_node(id, name, val_node).as(Macros::Value | Syntax::Node | Nil) : nil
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
      StableHash.hash(String.build do |io|
        io << "annotations\0" << def_map[id].full_name << '\0'
        io << (match_id ? def_map[match_id].full_name : "*") << '\0' << nodes.size
        nodes.each { |n| io << '\0' << n.text }
      end)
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
        nodes = annotation_nodes(def_map, type_id, match_id, Syntax::Parser.new)
        digest_annotation_opt(def_map, type_id, match_id, nodes.first?)
      when "annotations"
        match_id = if a = arg
                     DeclHost.type_id_by_full_name(def_map, a) || return nil
                   end
        nodes = annotation_nodes(def_map, type_id, match_id, Syntax::Parser.new)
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
    @staged_constants = {} of {TypeId, String} => {Macros::Value, UInt64}

    def initialize(
      @def_map : DefMap,
      @scope : TypeId,
      @file : FileId,
      @flags : Set(String) = Set(String).new,
      @crystal_version : String? = nil,
      @node_loader : Site -> Syntax::Node? = ->(_s : Site) { nil.as(Syntax::Node?) },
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

    def stage_constant_node(owner : TypeId, name : String, val_node : Syntax::Node) : Macros::Value | Syntax::Node
      key = {owner, name}
      if existing = @staged_constants[key]?
        return existing[0]
      end
      return val_node unless DeclHost.container_syntax_node?(val_node)
      converted = Macros::Converter.new(self, "", 1).convert(val_node)
      return val_node unless converted.mutable_container?
      init_digest = Macros.value_digest(converted)
      @staged_constants[key] = {converted, init_digest}
      converted
    end

    def mutated_constants? : Bool
      @staged_constants.any? do |_, (working, init_digest)|
        Macros.value_digest(working) != init_digest
      end
    end

    # Atomically commits all mutated staged constants to `@def_map.constant_values`.
    # Computes all digests before writing so a cyclic value fails closed cleanly.
    def commit_constants : Bool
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

    # Resolves a type path from *scope* in *def_map*, rejecting nilable/pointer
    # syntax that `DefMap.strip_generics` would otherwise silently drop.
    def self.resolve_type(def_map : DefMap, text : String, scope : TypeId) : TypeId?
      t = text.strip
      return nil if t.empty? || t.ends_with?('?') || t.ends_with?('*')
      def_map.lookup_path(t, scope)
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
      return {nil, 0_u64} if t.empty? || t.ends_with?('?') || t.ends_with?('*')

      # 1. An in-scope constant shadows an outer type of the same name.
      if owner = def_map.shadowing_constant_owner(t, scope)
        return resolve_constant_in(def_map, owner, t, node_loader, host) || {nil.as(Macros::TypeRef | Macros::Value | Syntax::Node | Nil), 0_u64}
      end

      # 2. Unbound type parameter of the current scope (`class Box(T)`).
      if def_map[scope].type_params.includes?(t)
        return {ParamTypeRef.new(t), StableHash.hash("P\0#{t}")}
      end

      # 3. Type path lookup (including `.class` metaclass suffix).
      metaclass = false
      lookup_text = if t.ends_with?(".class")
                      metaclass = true
                      t.rchop(".class")
                    else
                      t
                    end

      if id = def_map.lookup_path(lookup_text, scope)
        digest = StableHash.hash("T\0#{def_map[id].full_name}\0#{def_map[id].type_params.join(",")}\0#{metaclass}")
        ref = host ? DeclTypeRef.new(def_map, id, metaclass, host).as(Macros::TypeRef) : nil
        return {ref, digest}
      end

      # 4. Constant lookup (`A::C`, `::C`, or bare `C` walking enclosing scopes).
      if !metaclass && (res = resolve_constant(def_map, t, scope, node_loader, host))
        return res
      end

      {nil, 0_u64}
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
        owner = prefix.empty? ? DefMap::PROGRAM : def_map.lookup_path(prefix, scope)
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
      val = host ? host.stage_constant_node(declaring_owner, name, val_node).as(Macros::TypeRef | Macros::Value | Syntax::Node | Nil) : nil
      {val, digest}
    end
  end
end
