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
    abstract def substitute(def_map : DefMap, map : Hash(String, ResolvedType)) : ResolvedType

    def to_s(def_map : DefMap) : String
      String.build { |io| write_to_s(def_map, io) }
    end

    def digest(def_map : DefMap) : UInt64
      StableHash.build { |io| write_digest(def_map, io) }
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
      return false unless a.size == b.size
      a.size.times do |i|
        return false unless a[i] == b[i]
      end
      true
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
          io << '('
          info.type_params.join(io, ", ")
          io << ')'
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

    def substitute(def_map : DefMap, map : Hash(String, ResolvedType)) : ResolvedType
      return self if map.empty?
      args = @type_args || return self
      substituted = args.map(&.substitute(def_map, map))
      ResolvedNamed.new(@id, @metaclass, substituted)
    end
  end

  class ResolvedUnion < ResolvedType
    getter members : Array(ResolvedType)
    getter? metaclass : Bool

    def initialize(@members : Array(ResolvedType), @metaclass : Bool = false)
    end

    def ==(other : ResolvedType) : Bool
      return false unless other.is_a?(ResolvedUnion) && other.metaclass? == @metaclass &&
                          other.members.size == @members.size
      @members.size.times do |i|
        return false unless other.members[i] == @members[i]
      end
      true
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

    def substitute(def_map : DefMap, map : Hash(String, ResolvedType)) : ResolvedType
      return self if map.empty?
      substituted = @members.map(&.substitute(def_map, map))
      DeclTypeExpr.combine_union(def_map, substituted, @metaclass) || self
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

    def substitute(def_map : DefMap, map : Hash(String, ResolvedType)) : ResolvedType
      map[@name]? || self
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
    MAX_ALIAS_DEPTH   = 16
    MAX_PARSE_DEPTH   = 32
    MAX_GENERIC_DEPTH = 16

    def self.parse(text : String, def_map : DefMap, scope : TypeId) : ResolvedType?
      new(text, def_map, scope).run
    end

    # Resolves *text* only when it syntactically denotes a single named type
    # path (optionally with balanced generic arguments, no `?`/`*`/`.class`/
    # union/tuple/proc syntax) and resolves to a non-metaclass named type
    # (following aliases, rejecting aliases to unions/nilables/metaclasses).
    def self.parse_named_type_id(text : String, def_map : DefMap, scope : TypeId) : TypeId?
      t = text.strip
      return nil if t.empty?
      bare_path, has_args = extract_named_path(t) || return nil
      if resolved = parse(t, def_map, scope)
        return (resolved.is_a?(ResolvedNamed) && !resolved.metaclass?) ? resolved.id : nil
      end
      return nil unless has_args
      # Non-type or variadic generic args (e.g. `StaticArray(Int32, 4)` or
      # `include VariadicMod(A, B)`): resolve the bare head path instead.
      if head = parse(bare_path, def_map, scope)
        return (head.is_a?(ResolvedNamed) && !head.metaclass?) ? head.id : nil
      end
      nil
    end

    # Validates `'::'? Const ('(' ... ')')? ('::' Const ('(' ... ')')?)*` and
    # returns `{bare_path_without_generic_args, had_generic_args}`, or `nil`
    # when any postfix (`?`, `*`, `.class`), union (`|`), or other syntax is
    # present.
    private def self.extract_named_path(text : String) : {String, Bool}?
      bytes = text.to_slice
      n = bytes.size
      i = 0
      has_args = false
      bare = String.build do |io|
        if i + 1 < n && bytes[i] == ':'.ord && bytes[i + 1] == ':'.ord
          io << "::"
          i += 2
        end
        loop do
          return nil if i >= n
          c = bytes[i].unsafe_chr
          return nil unless c.ascii_uppercase?
          seg_start = i
          i += 1
          while i < n
            ch = bytes[i].unsafe_chr
            break unless ch.ascii_alphanumeric? || ch == '_'
            i += 1
          end
          io.write(bytes[seg_start, i - seg_start])
          if i < n && bytes[i] == '('.ord
            close = Syntax::Scan.matching_delimiter(text, i, '('.ord.to_u8, ')'.ord.to_u8) || return nil
            has_args = true
            i = close + 1
          end
          if i + 1 < n && bytes[i] == ':'.ord && bytes[i + 1] == ':'.ord
            io << "::"
            i += 2
          else
            break
          end
        end
      end
      return nil unless i == n
      {bare, has_args}
    end

    # Resolves generic type parameter bindings inherited by *scope* through
    # `include Mod(Args)` and `class Sub < Base(Args)` (transitively, with
    # last-included winning over earlier includes and superclasses, matching
    # Crystal's ancestor lookup order).
    def self.inherited_type_param_bindings(
      def_map : DefMap,
      scope : TypeId,
      resolving_ancestors : Set(TypeId) = Set(TypeId).new,
    ) : Hash(String, ResolvedType)
      bindings = {} of String => ResolvedType
      return bindings if scope == DefMap::PROGRAM
      info = def_map[scope]
      return bindings if info.include_refs.empty? && info.superclass_refs.empty?
      visited = Set{scope}
      walk_inherited_bindings(def_map, scope, {} of String => ResolvedType, visited, bindings, resolving_ancestors, 0)
      bindings
    end

    private def self.walk_inherited_bindings(
      def_map : DefMap,
      cur_id : TypeId,
      cur_local : Hash(String, ResolvedType),
      visited : Set(TypeId),
      bindings : Hash(String, ResolvedType),
      resolving_ancestors : Set(TypeId),
      depth : Int32,
    ) : Nil
      return if depth >= MAX_GENERIC_DEPTH
      info = def_map[cur_id]
      ns = info.namespace || DefMap::PROGRAM

      # Included modules (last included first), then superclass.
      info.include_refs.reverse_each do |(text, _)|
        walk_parent_binding(def_map, text, cur_id, ns, cur_local, visited, bindings, resolving_ancestors, depth, is_super: false)
      end
      info.superclass_refs.each do |(text, _)|
        walk_parent_binding(def_map, text, cur_id, ns, cur_local, visited, bindings, resolving_ancestors, depth, is_super: true)
      end
    end

    private def self.walk_parent_binding(
      def_map : DefMap,
      text : String,
      cur_id : TypeId,
      fallback_ns : TypeId,
      cur_local : Hash(String, ResolvedType),
      visited : Set(TypeId),
      bindings : Hash(String, ResolvedType),
      resolving_ancestors : Set(TypeId),
      depth : Int32,
      *,
      is_super : Bool,
    ) : Nil
      return unless resolving_ancestors.add?(cur_id)
      resolved = begin
        res = new(text, def_map, cur_id,
          resolving_ancestors: resolving_ancestors,
          preserve_identity_args: true,
        ).run
        if is_super && res.is_a?(ResolvedNamed) && res.id == cur_id && fallback_ns != cur_id
          res = new(text, def_map, fallback_ns,
            resolving_ancestors: resolving_ancestors,
            preserve_identity_args: true,
          ).run
        elsif res.nil? && fallback_ns != cur_id
          res = new(text, def_map, fallback_ns,
            resolving_ancestors: resolving_ancestors,
            preserve_identity_args: true,
          ).run
        end
        res
      ensure
        resolving_ancestors.delete(cur_id)
      end

      return unless resolved.is_a?(ResolvedNamed) && !resolved.metaclass?
      parent_id = resolved.id
      return unless visited.add?(parent_id)

      parent_info = def_map[parent_id]
      next_local = {} of String => ResolvedType
      if args = resolved.type_args
        parent_info.type_params.each_with_index do |param, i|
          if arg = args[i]?
            bound = cur_local.empty? ? arg : arg.substitute(def_map, cur_local)
            next_local[param] = bound
            bindings[param] = bound unless bindings.has_key?(param)
          end
        end
      end

      walk_inherited_bindings(def_map, parent_id, next_local, visited, bindings, resolving_ancestors, depth + 1)
    end

    def self.combine_union(def_map : DefMap, items : Array(ResolvedType), metaclass : Bool = false) : ResolvedType?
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
      if flat.size == 1
        only = flat[0]
        if metaclass && only.is_a?(ResolvedNamed) && !only.metaclass?
          return ResolvedNamed.new(only.id, true, only.type_args)
        end
        return only
      end

      flat.sort_by! do |m|
        is_nil = m.is_a?(ResolvedNamed) && !m.metaclass? && m.type_args.nil? && def_map[m.id].full_name == "Nil"
        {is_nil ? 1 : 0, m.to_s(def_map)}
      end
      ResolvedUnion.new(flat, metaclass)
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
    @inherited_bindings : Hash(String, ResolvedType)? = nil

    def initialize(
      @text : String,
      @def_map : DefMap,
      @scope : TypeId,
      @alias_depth : Int32 = 0,
      @in_generic_args : Int32 = 0,
      @expanding : Hash(TypeId, Int32) = {} of TypeId => Int32,
      @cycles_hit : Set(TypeId) = Set(TypeId).new,
      @parse_depth : Int32 = 0,
      @resolving_ancestors : Set(TypeId) = Set(TypeId).new,
      @preserve_identity_args : Bool = false,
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

      # Inherited generic type parameter (`T` or `T::Nested` from `include Mod(Arg)`
      # or `class Sub < Base(Arg)`), checked after own direct nested types so local
      # declarations still win, but before outer namespaces.
      if !path.starts_with?("::") && !@resolving_ancestors.includes?(@scope)
        if idx = path.index("::")
          head = path[0, idx]
          rest = path[idx + 2..]
          if !@def_map[@scope].types.has_key?(head) && (bound = inherited_binding(head))
            if bound.is_a?(ResolvedNamed) && !bound.metaclass?
              if nested_id = lookup_nested_from(bound.id, rest)
                return finalize_resolved_id(nested_id, args)
              end
            end
            return nil
          end
        elsif args.nil? && !@def_map[@scope].types.has_key?(path)
          if bound = inherited_binding(path)
            return bound
          end
        end
      end

      id = @def_map.lookup_path_raw(path, @scope) || return nil
      finalize_resolved_id(id, args)
    end

    private def inherited_binding(name : String) : ResolvedType?
      bindings = @inherited_bindings ||= DeclTypeExpr.inherited_type_param_bindings(@def_map, @scope, @resolving_ancestors)
      bindings[name]?
    end

    private def lookup_nested_from(root_id : TypeId, rest : String) : TypeId?
      cur = root_id
      rest.split("::") do |seg|
        return nil if seg.empty?
        cur = @def_map.resolve_alias(cur)
        cur = @def_map.lookup_path_item(seg, cur, lookup_self: false, lookup_in_namespace: false) || return nil
      end
      cur
    end

    private def finalize_resolved_id(id : TypeId, args : Array(ResolvedType)?) : ResolvedType?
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

      # Normalize uninstantiated identity `Box(T)` == `Box` unless preserving
      # explicit generic arguments while walking ancestor bindings.
      if !@preserve_identity_args && (0...args.size).all? { |i| (a = args[i]).is_a?(ResolvedParam) && a.name == params[i] }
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
      DeclTypeExpr.combine_union(@def_map, items, false)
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
