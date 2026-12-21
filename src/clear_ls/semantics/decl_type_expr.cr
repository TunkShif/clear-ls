require "./def_map"
require "../base/stable_hash"
require "../macros/interpreter"

module ClearLS::Semantics
  # Host-independent resolved type tree produced by `DeclTypeExpr.parse`.
  # Materialized into `Macros::TypeRef` nodes via `#to_type_ref` when a
  # `DeclHost` is active, and digested via `#digest` for `PathRead` checks
  # without allocating `TypeRef` objects.
  abstract class ResolvedType
    abstract def ==(other : ResolvedType) : Bool
    abstract def write_to_s(def_map : DefMap, io : IO, *, skip_union_parens : Bool = false) : Nil
    abstract def write_digest(def_map : DefMap, io : IO) : Nil
    abstract def nilable?(def_map : DefMap, seen_aliases : Set(TypeId) = Set(TypeId).new) : Bool
    abstract def to_type_ref(def_map : DefMap, host : DeclHost) : Macros::TypeRef

    def to_s(def_map : DefMap) : String
      String.build { |io| write_to_s(def_map, io) }
    end

    def digest(def_map : DefMap) : UInt64
      StableHash.hash(String.build { |io| write_digest(def_map, io) })
    end
  end

  class ResolvedNamed < ResolvedType
    getter id : TypeId
    getter? metaclass : Bool
    getter type_args : Array(ResolvedType)?

    def initialize(@id : TypeId, @metaclass : Bool = false, @type_args : Array(ResolvedType)? = nil)
    end

    def ==(other : ResolvedType) : Bool
      return false unless other.is_a?(ResolvedNamed) && other.id == @id && other.metaclass? == @metaclass
      a, b = @type_args, other.type_args
      return a.nil? && b.nil? if a.nil? || b.nil?
      a.size == b.size && a.zip(b).all? { |x, y| x == y }
    end

    def write_to_s(def_map : DefMap, io : IO, *, skip_union_parens : Bool = false) : Nil
      if @id == DefMap::PROGRAM
        io << "main"
      else
        info = def_map[@id]
        io << info.full_name
        if args = @type_args
          io << '('
          args.each_with_index do |arg, i|
            io << ", " if i > 0
            arg.write_to_s(def_map, io, skip_union_parens: true)
          end
          io << ')'
        elsif !info.type_params.empty?
          io << '(' << info.type_params.join(", ") << ')'
        end
      end
      io << ".class" if @metaclass
    end

    def write_digest(def_map : DefMap, io : IO) : Nil
      info = def_map[@id]
      if args = @type_args
        io << "G:" << info.full_name.bytesize << ':' << info.full_name << ':'
        io << (@metaclass ? '1' : '0') << ':' << args.size << '['
        args.each_with_index do |arg, i|
          io << ',' if i > 0
          arg.write_digest(def_map, io)
        end
        io << ']'
      else
        params = info.type_params.join(",")
        io << "T:" << info.full_name.bytesize << ':' << info.full_name << ':'
        io << params.bytesize << ':' << params << ':' << (@metaclass ? '1' : '0')
        if info.kind.alias?
          detail = info.sites.first?.try(&.item.detail) || ""
          io << ":A:" << detail.bytesize << ':' << detail
        end
      end
    end

    def nilable?(def_map : DefMap, seen_aliases : Set(TypeId) = Set(TypeId).new) : Bool
      return false if @metaclass || @type_args
      if def_map[@id].kind.alias?
        return false unless seen_aliases.add?(@id)
        expanded = DeclTypeExpr.expand_alias(def_map, @id)
        return expanded ? expanded.nilable?(def_map, seen_aliases) : false
      end
      nil_id = def_map.program.types["Nil"]? || return false
      @id == nil_id || def_map.ancestors(nil_id).includes?(@id)
    end

    def to_type_ref(def_map : DefMap, host : DeclHost) : Macros::TypeRef
      args = @type_args.try(&.map(&.to_type_ref(def_map, host)))
      DeclTypeRef.new(def_map, @id, @metaclass, host, args)
    end
  end

  class ResolvedUnion < ResolvedType
    getter members : Array(ResolvedType)
    getter? metaclass : Bool

    def initialize(@members : Array(ResolvedType), @metaclass : Bool = false)
    end

    def ==(other : ResolvedType) : Bool
      other.is_a?(ResolvedUnion) && other.metaclass? == @metaclass &&
        other.members.size == @members.size &&
        other.members.zip(@members).all? { |a, b| a == b }
    end

    def write_to_s(def_map : DefMap, io : IO, *, skip_union_parens : Bool = false) : Nil
      if @metaclass
        io << '('
        @members.each_with_index do |m, i|
          io << " | " if i > 0
          m.write_to_s(def_map, io, skip_union_parens: false)
        end
        io << ").class"
      else
        io << '(' unless skip_union_parens
        @members.each_with_index do |m, i|
          io << " | " if i > 0
          m.write_to_s(def_map, io, skip_union_parens: false)
        end
        io << ')' unless skip_union_parens
      end
    end

    def write_digest(def_map : DefMap, io : IO) : Nil
      io << "U:" << (@metaclass ? '1' : '0') << ':' << @members.size << '['
      @members.each_with_index do |m, i|
        io << ',' if i > 0
        m.write_digest(def_map, io)
      end
      io << ']'
    end

    def nilable?(def_map : DefMap, seen_aliases : Set(TypeId) = Set(TypeId).new) : Bool
      !@metaclass && @members.any?(&.nilable?(def_map, seen_aliases))
    end

    def to_type_ref(def_map : DefMap, host : DeclHost) : Macros::TypeRef
      UnionTypeRef.new(def_map, @members.map(&.to_type_ref(def_map, host)), @metaclass, host)
    end
  end

  class ResolvedParam < ResolvedType
    getter name : String

    def initialize(@name : String)
    end

    def ==(other : ResolvedType) : Bool
      other.is_a?(ResolvedParam) && other.name == @name
    end

    def write_to_s(def_map : DefMap, io : IO, *, skip_union_parens : Bool = false) : Nil
      io << @name
    end

    def write_digest(def_map : DefMap, io : IO) : Nil
      io << "P:" << @name.bytesize << ':' << @name
    end

    def nilable?(def_map : DefMap, seen_aliases : Set(TypeId) = Set(TypeId).new) : Bool
      false
    end

    def to_type_ref(def_map : DefMap, host : DeclHost) : Macros::TypeRef
      ParamTypeRef.new(@name)
    end
  end

  # Declaration-time type-expression parser over an in-progress `DefMap`.
  #
  # Unlike `Types::TypeExprParser` (which needs a `TypeTable` and applies
  # inference-style class merging), this parser keeps unions unmerged,
  # sorts members alphabetically with `Nil` last, expands aliases in their
  # declaring namespace (preserving guarded recursive aliases nominally
  # inside generic arguments), and fails closed on any unsupported syntax or
  # unresolvable member.
  class DeclTypeExpr
    MAX_ALIAS_DEPTH = 16
    MAX_PARSE_DEPTH = 32

    def self.parse(text : String, def_map : DefMap, scope : TypeId) : ResolvedType?
      new(text, def_map, scope).run
    end

    def self.expand_alias(def_map : DefMap, alias_id : TypeId) : ResolvedType?
      info = def_map[alias_id]
      return nil unless info.kind.alias?
      target = info.sites.first?.try(&.item.detail) || return nil
      ns = info.namespace || DefMap::PROGRAM
      expanding = {alias_id => 0}
      cycles_hit = Set(TypeId).new
      new(target, def_map, ns, 1, 0, expanding, cycles_hit).run
    end

    @pos = 0

    def initialize(
      @text : String,
      @def_map : DefMap,
      @scope : TypeId,
      @alias_depth : Int32 = 0,
      @in_generic_args : Int32 = 0,
      @expanding : Hash(TypeId, Int32) = {} of TypeId => Int32,
      @cycles_hit : Set(TypeId) = Set(TypeId).new,
      @parse_depth : Int32 = 0,
    )
    end

    def run : ResolvedType?
      res = parse_union || return nil
      skip_ws
      @pos == @text.size ? res : nil
    end

    # union := postfix ('|' postfix)*
    private def parse_union : ResolvedType?
      first = parse_postfix || return nil
      members = [first]
      while accept('|')
        nxt = parse_postfix || return nil
        members << nxt
      end
      members.size == 1 ? first : make_union(members)
    end

    # postfix := primary ('?' | '**' | '*' | '.class')*
    private def parse_postfix : ResolvedType?
      cur = parse_primary || return nil
      loop do
        skip_ws
        if accept_raw('?')
          nil_id = @def_map.program.types["Nil"]? || return nil
          cur = make_union([cur, ResolvedNamed.new(nil_id, false, nil)]) || return nil
        elsif peek_str("**")
          @pos += 2
          ptr_id = @def_map.program.types["Pointer"]? || return nil
          inner = instantiate_generic(ptr_id, [cur.as(ResolvedType)]) || return nil
          cur = instantiate_generic(ptr_id, [inner.as(ResolvedType)]) || return nil
        elsif accept_raw('*')
          ptr_id = @def_map.program.types["Pointer"]? || return nil
          cur = instantiate_generic(ptr_id, [cur.as(ResolvedType)]) || return nil
        elsif peek_str(".class") && !ident_char?(@text[@pos + 6]?)
          @pos += 6
          case cur
          when ResolvedNamed
            return nil if cur.metaclass?
            cur = ResolvedNamed.new(cur.id, true, cur.type_args)
          when ResolvedUnion
            return nil if cur.metaclass?
            cur = ResolvedUnion.new(cur.members, true)
          else
            return nil
          end
        else
          break
        end
      end
      cur
    end

    # primary := '(' union ')' | path generic_args?
    private def parse_primary : ResolvedType?
      skip_ws
      c = peek || return nil
      if c == '('
        return nil if @parse_depth >= MAX_PARSE_DEPTH
        @pos += 1
        @parse_depth += 1
        inner = parse_union
        @parse_depth -= 1
        return nil unless inner && accept(')')
        return inner
      end
      parse_path_expr
    end

    # path_expr := 'self' | '::'? Const ('::' Const)* generic_args?
    private def parse_path_expr : ResolvedType?
      if peek_str("self") && !ident_char?(@text[@pos + 4]?)
        return nil if @scope == DefMap::PROGRAM
        @pos += 4
        return ResolvedNamed.new(@scope, false, nil)
      end

      start = @pos
      @pos += 2 if peek_str("::")
      loop do
        c = peek
        return nil unless c && c.ascii_uppercase?
        while ident_char?(@text[@pos]?)
          @pos += 1
        end
        break unless peek_str("::")
        nxt = @text[@pos + 2]?
        return nil unless nxt && nxt.ascii_uppercase?
        @pos += 2
      end
      path = @text[start...@pos]
      return nil if path.empty?

      args : Array(ResolvedType)? = nil
      if peek == '('
        return nil if @parse_depth >= MAX_PARSE_DEPTH
        @pos += 1
        skip_ws
        return nil if accept_raw(')')
        parsed = [] of ResolvedType
        @parse_depth += 1
        @in_generic_args += 1
        begin
          loop do
            arg = parse_union || return nil
            parsed << arg
            skip_ws
            break unless accept_raw(',')
          end
        ensure
          @in_generic_args -= 1
          @parse_depth -= 1
        end
        return nil unless accept(')')
        args = parsed
      end

      resolve_path_expr(path, args)
    end

    private def resolve_path_expr(path : String, args : Array(ResolvedType)?) : ResolvedType?
      # Built-in `Union(A, B, ...)` generic syntax (matches `A | B`).
      if args && (path == "Union" || path == "::Union")
        found = @def_map.lookup_path_raw(path, @scope)
        if found.nil? || @def_map[found].full_name == "Union"
          return make_union(args)
        end
      end

      # Unbound type parameter of the current scope (`class Box(T)`).
      if !path.includes?("::") && args.nil? && @def_map[@scope].type_params.includes?(path)
        return ResolvedParam.new(path)
      end

      id = @def_map.lookup_path_raw(path, @scope) || return nil
      if @def_map[id].kind.alias?
        base = resolve_alias_node(id) || return nil
        return base if args.nil?
        return nil unless base.is_a?(ResolvedNamed) && !base.metaclass? && base.type_args.nil?
        return instantiate_generic(base.id, args)
      end

      args ? instantiate_generic(id, args) : ResolvedNamed.new(id, false, nil)
    end

    private def instantiate_generic(id : TypeId, args : Array(ResolvedType)) : ResolvedType?
      info = @def_map[id]
      params = info.type_params
      return nil if params.empty? || params.size != args.size
      return nil if variadic_generic?(info)

      # Normalize uninstantiated identity `Box(T)` == `Box`.
      if args.zip(params).all? { |a, p| a.is_a?(ResolvedParam) && a.name == p }
        return ResolvedNamed.new(id, false, nil)
      end

      ResolvedNamed.new(id, false, args)
    end

    private def variadic_generic?(info : TypeInfo) : Bool
      return true if info.full_name.in?("Tuple", "NamedTuple", "Proc", "Union")
      return true if info.type_params.any?(&.starts_with?('*'))
      info.sites.any? { |s| s.item.header.try(&.splat_index) != nil }
    end

    private def resolve_alias_node(id : TypeId) : ResolvedType?
      if entered_depth = @expanding[id]?
        if @in_generic_args > entered_depth
          @cycles_hit.add(id)
          return ResolvedNamed.new(id, false, nil)
        end
        return nil
      end
      return nil if @alias_depth >= MAX_ALIAS_DEPTH

      info = @def_map[id]
      target = info.sites.first?.try(&.item.detail) || return nil
      alias_ns = info.namespace || DefMap::PROGRAM

      @expanding[id] = @in_generic_args
      expanded = begin
        DeclTypeExpr.new(
          target,
          @def_map,
          alias_ns,
          @alias_depth + 1,
          @in_generic_args,
          @expanding,
          @cycles_hit,
          @parse_depth,
        ).run
      ensure
        @expanding.delete(id)
      end
      return nil unless expanded

      if @cycles_hit.delete(id) && @in_generic_args > 0
        return ResolvedNamed.new(id, false, nil)
      end

      expanded
    end

    private def make_union(items : Array(ResolvedType)) : ResolvedType?
      flat = [] of ResolvedType
      items.each do |item|
        if item.is_a?(ResolvedUnion) && !item.metaclass?
          item.members.each do |m|
            flat << m unless flat.any? { |existing| existing == m }
          end
        else
          flat << item unless flat.any? { |existing| existing == item }
        end
      end
      return nil if flat.empty?
      return flat[0] if flat.size == 1

      flat.sort_by! { |m| {nil_node?(m) ? 1 : 0, m.to_s(@def_map)} }
      ResolvedUnion.new(flat, false)
    end

    private def nil_node?(node : ResolvedType) : Bool
      node.is_a?(ResolvedNamed) && !node.metaclass? && node.type_args.nil? &&
        @def_map[node.id].full_name == "Nil"
    end

    private def ident_char?(c : Char?) : Bool
      !!c && (c.alphanumeric? || c == '_')
    end

    private def peek : Char?
      @text[@pos]?
    end

    private def peek_str(s : String) : Bool
      @text[@pos, s.size]? == s
    end

    private def skip_ws : Nil
      while (c = peek) && c.whitespace?
        @pos += 1
      end
    end

    private def accept(c : Char) : Bool
      skip_ws
      accept_raw(c)
    end

    private def accept_raw(c : Char) : Bool
      return false unless peek == c
      @pos += 1
      true
    end
  end
end
