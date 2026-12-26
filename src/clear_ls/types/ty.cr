require "../semantics/def_map"

module ClearLS::Types
  # Interned type handle. Equal types share one id within a `TypeTable`.
  record TyId, value : Int32

  enum TyKind
    Unknown # nothing known (open)
    Named   # a DefMap type, optionally with generic args
    Union
    Tuple
    NamedTuple
    Proc
    Metaclass # `Foo.class`, the type of the constant `Foo`
    TypeParam # unresolved generic parameter `T` inside its owner
    NoReturn
    # A value not computed yet (fixed-point seed: a recursive call's result,
    # a summary's `yield`). Vanishes from unions like NoReturn but does not
    # end control flow; standing alone it reads as unknown.
    Pending
    # `Void` (built into the compiler; only meaningful in C bindings and
    # `Pointer(Void)`).
    Void
  end

  # Shared empty arrays for immutable `Ty` fields so bare types avoid heap
  # allocations on construction and interning lookups.
  EMPTY_ARGS  = [] of TyId
  EMPTY_NAMES = [] of String

  # Structural type. Generic args, union members, tuple elements, and proc
  # params+return all live in `args`; named tuple keys in `names`.
  struct Ty
    getter kind : TyKind
    getter def_id : Semantics::TypeId?
    getter args : Array(TyId)
    getter names : Array(String)
    # TypeParam name.
    getter param : String?

    def initialize(@kind, @def_id = nil, @args = EMPTY_ARGS, @names = EMPTY_NAMES, @param = nil)
    end
  end

  # Interns types and formats them. One table per DefMap generation.
  class TypeTable
    getter def_map : Semantics::DefMap
    @types = [] of Ty
    @ids = {} of Ty => TyId
    @bare_named = {} of Semantics::TypeId => TyId
    @top_level_named = {} of String => TyId?
    @nil_def_id : Semantics::TypeId? = nil

    getter unknown : TyId
    getter no_return : TyId
    getter pending : TyId
    getter void : TyId
    getter nil_ty : TyId

    def initialize(@def_map)
      @unknown = intern(Ty.new(TyKind::Unknown))
      @no_return = intern(Ty.new(TyKind::NoReturn))
      @pending = intern(Ty.new(TyKind::Pending))
      @void = intern(Ty.new(TyKind::Void))
      @nil_def_id = @def_map.lookup_path("Nil", Semantics::DefMap::PROGRAM)
      @nil_ty = @nil_def_id.try { |d| named(d) } || @unknown
    end

    def [](id : TyId) : Ty
      @types[id.value]
    end

    def size : Int32
      @types.size
    end

    def intern(ty : Ty) : TyId
      @ids[ty] ||= begin
        @types << ty
        TyId.new(@types.size - 1)
      end
    end

    def named(def_id : Semantics::TypeId, args = EMPTY_ARGS) : TyId
      if args.empty?
        return @bare_named[def_id] ||= intern(Ty.new(TyKind::Named, def_id, EMPTY_ARGS))
      end
      intern(Ty.new(TyKind::Named, def_id, args))
    end

    # Looks a stdlib/top-level type up by name (`String`, `Int32`, `Nil`).
    def named?(name : String, args = EMPTY_ARGS) : TyId?
      if args.empty?
        return @top_level_named.fetch(name) do
          @top_level_named[name] = @def_map.lookup_path(name, Semantics::DefMap::PROGRAM).try { |d| named(d) }
        end
      end
      @def_map.lookup_path(name, Semantics::DefMap::PROGRAM).try { |d| named(d, args) }
    end

    def named!(name : String, args = EMPTY_ARGS) : TyId
      named?(name, args) || @unknown
    end

    @aliases = {} of Semantics::TypeId => TyId
    @generic_bindings_cache = {} of {Semantics::TypeId, Array(TyId)} => {Hash(String, TyId), Hash(Semantics::TypeId, Hash(String, TyId))}
    @class_generic_bindings_cache = {} of {Semantics::TypeId, Array(TyId)} => {Hash(String, TyId), Hash(Semantics::TypeId, Hash(String, TyId))}

    # Expansion of an alias, computed once; while computing (recursive
    # aliases) the alias stays a nominal type.
    def alias_target(id : Semantics::TypeId, & : -> TyId) : TyId
      if t = @aliases[id]?
        return t
      end
      @aliases[id] = named(id)
      @aliases[id] = yield
    end

    def metaclass(instance : TyId) : TyId
      intern(Ty.new(TyKind::Metaclass, args: [instance]))
    end

    def type_param(name : String) : TyId
      intern(Ty.new(TyKind::TypeParam, param: name))
    end

    def tuple(elems : Array(TyId)) : TyId
      intern(Ty.new(TyKind::Tuple, args: elems))
    end

    def named_tuple(names : Array(String), elems : Array(TyId)) : TyId
      intern(Ty.new(TyKind::NamedTuple, args: elems, names: names))
    end

    def proc(params : Array(TyId), ret : TyId) : TyId
      intern(Ty.new(TyKind::Proc, args: params + [ret]))
    end

    # Flattened, deduplicated union without ancestor or tuple merging, sorted
    # alphabetically with `Nil` last (used when rebinding macro-level unions).
    def raw_union(members : Enumerable(TyId)) : TyId
      flat = [] of TyId
      members.each do |m|
        t = self[m]
        case t.kind
        when .union?                then t.args.each { |a| flat << a unless flat.includes?(a) }
        when .no_return?, .pending? then next
        when .unknown?              then return @unknown
        else                             flat << m unless flat.includes?(m)
        end
      end
      return @no_return if flat.empty?
      return flat.first if flat.size == 1
      flat.sort_by! { |id| {nil_type?(id) ? 1 : 0, to_s(id)} }
      intern(Ty.new(TyKind::Union, args: flat))
    end

    # Fast two-member union without allocating an intermediate input array.
    def union(a : TyId, b : TyId) : TyId
      return a if a == b
      ka = self[a].kind
      kb = self[b].kind
      return @unknown if ka.unknown? || kb.unknown?
      return b if ka.no_return? || ka.pending?
      return a if kb.no_return? || kb.pending?
      union({a, b})
    end

    # Flattened, deduplicated, ordered union. Unknown absorbs everything
    # (an unknown member means we cannot list the alternatives), NoReturn
    # disappears.
    def union(members : Enumerable(TyId)) : TyId
      flat = [] of TyId
      members.each do |m|
        t = self[m]
        case t.kind
        when .union?                then t.args.each { |a| flat << a unless flat.includes?(a) }
        when .no_return?, .pending? then next
        when .unknown?              then return @unknown
        else                             flat << m unless flat.includes?(m)
        end
      end
      return @no_return if flat.empty?
      return flat.first if flat.size == 1
      flat.sort_by! { |id| {nil_type?(id) ? 1 : 0, id.value} }
      flat = merge_tuples(flat)
      flat = merge_ancestors(flat)
      return flat.first if flat.size == 1
      flat.sort_by! { |id| {nil_type?(id) ? 1 : 0, id.value} }
      intern(Ty.new(TyKind::Union, args: flat))
    end

    # Compiler's `type_combine`: a member merges into the first earlier
    # member whose least common ancestor is a virtual root (`Foo | Bar` →
    # `Base`). One pass, no re-merge afterwards.
    private def merge_ancestors(members : Array(TyId)) : Array(TyId)
      return members if members.count { |m| mergeable?(self[m]) } < 2
      combined = [members[0]]
      (1...members.size).each do |idx|
        t2 = members[idx]
        merged = false
        combined.each_with_index do |t1, i|
          if (l = lca(t1, t2)) && virtual_root?(l)
            combined[i] = l
            merged = true
            break
          end
        end
        combined << t2 unless merged
      end
      combined
    end

    # Can take part in ancestor merging: a named class, struct or module,
    # or the metaclass of a named class or struct.
    private def mergeable?(t : Ty) : Bool
      return mergeable_named?(t) if t.kind.named?
      t.kind.metaclass? && (inner = self[t.args[0]]).kind.named? && class_or_struct?(inner.def_id)
    end

    private def mergeable_named?(t : Ty) : Bool
      t.kind.named? && !!(k = t.def_id) && (class_or_struct?(k) || @def_map[k].kind.module?)
    end

    private def class_or_struct?(def_id : Semantics::TypeId?) : Bool
      !!(def_id && {Semantics::TypeKind::Class, Semantics::TypeKind::Struct}.includes?(@def_map[def_id].kind))
    end

    # The compiler's `virtual_root?`: every class but Object, Reference,
    # Value, Struct, Number, Int and Float (for metaclasses, the instance).
    private def virtual_root?(id : TyId) : Bool
      t = self[id]
      t = self[t.args[0]] if t.kind.metaclass?
      return false unless t.kind.named?
      !@def_map[t.def_id.not_nil!].full_name.in?("Object", "Reference", "Value", "Struct", "Number", "Int", "Float")
    end

    @lca_cache = {} of {TyId, TyId} => TyId?

    # Least common ancestor of two types, or nil when they have none or
    # cannot merge (different shapes, module only shared, enum, ...).
    def lca(a : TyId, b : TyId) : TyId?
      key = {a, b}
      @lca_cache.fetch(key) do
        @lca_cache[key] = compute_lca(a, b)
      end
    end

    private def compute_lca(a : TyId, b : TyId) : TyId?
      ta, tb = self[a], self[b]
      if ta.kind.metaclass? && tb.kind.metaclass?
        ia, ib = self[ta.args[0]], self[tb.args[0]]
        return nil unless class_or_struct?(ia.def_id) && class_or_struct?(ib.def_id)
        inner = lca_named(ta.args[0], tb.args[0])
        return inner && metaclass(inner)
      end
      return nil unless mergeable_named?(ta) && mergeable_named?(tb)
      lca_named(a, b)
    end

    # lca of two named types: the module when one is a module type of the
    # other, else the nearest common instantiated superclass.
    private def lca_named(a : TyId, b : TyId) : TyId?
      ta, tb = self[a], self[b]
      da, db = ta.def_id.not_nil!, tb.def_id.not_nil!
      ka, kb = @def_map[da].kind, @def_map[db].kind
      if ka.module? || kb.module?
        # One member IS the module; two types sharing an included module
        # do not merge (their superclass chains only meet at Reference).
        return a if ka.module? && @def_map.ancestors(db).includes?(da)
        return b if kb.module? && @def_map.ancestors(da).includes?(db)
        return nil
      end
      achain = instantiated_chain(da, ta.args)
      bchain = instantiated_chain(db, tb.args).to_set
      achain.each do |(d, args)|
        return named(d, args) if bchain.includes?({d, args})
      end
      nil
    end

    # The type and its superclasses as (def_id, concrete args) pairs,
    # each superclass's params instantiated from the subclass's.
    private def instantiated_chain(def_id : Semantics::TypeId, args : Array(TyId)) : Array({Semantics::TypeId, Array(TyId)})
      chain = [{def_id, args}]
      seen = Set{def_id}
      cur_id, cur_args = def_id, args
      # Cyclic superclasses (half-typed code) end the chain.
      while (sup = @def_map.superclass(cur_id)) && seen.add?(sup)
        sup_args = superclass_args(cur_id, cur_args, sup) || @def_map[sup].type_params.map { unknown }
        chain << {sup, sup_args}
        cur_id, cur_args = sup, sup_args
      end
      chain
    end

    # Args the superclass declaration gives *sup*'s params, in terms of
    # *def_id*'s args (`G1(Int32) < G(T)` → `[Int32]`).
    private def superclass_args(def_id : Semantics::TypeId, args : Array(TyId), sup : Semantics::TypeId) : Array(TyId)?
      info = @def_map[def_id]
      bindings = generic_bindings(def_id, args)
      info.superclass_refs.each do |(text, _)|
        p = TypeExprParser.parse(text, self, info.namespace || Semantics::DefMap::PROGRAM, info.type_params)
        pt = self[p]
        next unless pt.kind.named? && pt.def_id == sup
        return pt.args.map { |a| Subst.apply(self, a, bindings) }
      end
      nil
    end

    # Generic params of *def_id* bound to *args* (`Array(T)` + `[String]`
    # → T = String), plus bindings inherited transitively through
    # superclasses and includes (`UserQuery < User::BaseQuery` →
    # `include Avram::Queryable(User)` → `include Enumerable(T)` → T = User).
    def generic_bindings(def_id : Semantics::TypeId, args : Array(TyId)) : Hash(String, TyId)
      cached_generic_bindings(def_id, args)[0]
    end

    # Generic bindings specific to *ancestor* as inherited by *def_id*(*args*).
    # Preserves ancestor-specific bindings even when a type parameter name is
    # shadowed (e.g. `class Outer(T); include Parent(Array(T))`).
    def generic_bindings_for(def_id : Semantics::TypeId, args : Array(TyId), ancestor : Semantics::TypeId) : Hash(String, TyId)
      flat, by_anc = cached_generic_bindings(def_id, args)
      anc = by_anc[ancestor]? || return flat
      return flat if anc.all? { |k, v| flat[k]? == v }
      flat.merge(anc)
    end

    # Generic bindings specific to *ancestor* for metaclass dispatch on
    # *def_id*(*args*), walking `superclass_chain` and `extend_refs` (plus
    # each extended module's `include_refs`) without polluting instance bindings.
    def class_generic_bindings_for(def_id : Semantics::TypeId, args : Array(TyId), ancestor : Semantics::TypeId) : Hash(String, TyId)
      flat, by_anc = cached_class_generic_bindings(def_id, args)
      anc = by_anc[ancestor]? || return flat
      return flat if anc.all? { |k, v| flat[k]? == v }
      flat.merge(anc)
    end

    private def cached_class_generic_bindings(
      def_id : Semantics::TypeId,
      args : Array(TyId),
    ) : {Hash(String, TyId), Hash(Semantics::TypeId, Hash(String, TyId))}
      key = {def_id, args}
      if cached = @class_generic_bindings_cache[key]?
        return cached
      end
      flat, by_anc = cached_generic_bindings(def_id, args)
      ext_flat = flat.dup
      ext_by_anc = by_anc.dup
      visited = Set(Semantics::TypeId).new
      instantiated_chain(def_id, args).each do |(tid, targs)|
        info = @def_map[tid]
        local = {} of String => TyId
        info.type_params.each_with_index { |p, i| local[p] = targs[i]? || unknown }
        ns = info.namespace || Semantics::DefMap::PROGRAM
        self_t = named(tid, targs)
        info.extend_refs.reverse_each do |(text, _, resolved)|
          parent = if text == "self"
                     {tid, targs}
                   elsif text.includes?('(')
                     resolve_generic_ref(text, tid, ns, info.type_params, local, self_type: self_t)
                   elsif resolved
                     {resolved, [] of TyId}
                   else
                     resolve_generic_ref(text, tid, ns, info.type_params, local, self_type: self_t)
                   end
          walk_generic_bindings(parent[0], parent[1], visited, ext_flat, ext_by_anc) if parent
        end
      end
      @class_generic_bindings_cache[key] = {ext_flat, ext_by_anc}
    end

    private def cached_generic_bindings(
      def_id : Semantics::TypeId,
      args : Array(TyId),
    ) : {Hash(String, TyId), Hash(Semantics::TypeId, Hash(String, TyId))}
      key = {def_id, args}
      if cached = @generic_bindings_cache[key]?
        return cached
      end
      flat = {} of String => TyId
      by_anc = {} of Semantics::TypeId => Hash(String, TyId)
      visited = Set(Semantics::TypeId).new
      walk_generic_bindings(def_id, args, visited, flat, by_anc)
      @generic_bindings_cache[key] = {flat, by_anc}
    end

    private def walk_generic_bindings(
      cur_id : Semantics::TypeId,
      cur_args : Array(TyId),
      visited : Set(Semantics::TypeId),
      flat : Hash(String, TyId),
      by_anc : Hash(Semantics::TypeId, Hash(String, TyId)),
    ) : Nil
      return unless visited.add?(cur_id)
      info = @def_map[cur_id]
      local = {} of String => TyId
      info.type_params.each_with_index do |p, i|
        val = cur_args[i]? || unknown
        local[p] = val
        flat[p] = val unless flat.has_key?(p)
      end
      by_anc[cur_id] = local unless local.empty?

      ns = info.namespace || Semantics::DefMap::PROGRAM
      info.include_refs.each do |(text, _)|
        if parent = resolve_generic_ref(text, cur_id, ns, info.type_params, local)
          walk_generic_bindings(parent[0], parent[1], visited, flat, by_anc)
        end
      end
      info.superclass_refs.each do |(text, _)|
        if parent = resolve_generic_ref(text, ns, ns, info.type_params, local)
          walk_generic_bindings(parent[0], parent[1], visited, flat, by_anc)
        end
      end
    end

    private def resolve_generic_ref(
      text : String,
      primary_ns : Semantics::TypeId,
      fallback_ns : Semantics::TypeId,
      type_params : Array(String),
      local : Hash(String, TyId),
      *,
      self_type : TyId? = nil,
    ) : {Semantics::TypeId, Array(TyId)}?
      if text.includes?('(')
        pattern = TypeExprParser.parse(text, self, primary_ns, type_params, self_type)
        pt = self[pattern]
        if (!pt.kind.named? || pt.def_id.nil?) && primary_ns != fallback_ns
          pattern = TypeExprParser.parse(text, self, fallback_ns, type_params, self_type)
          pt = self[pattern]
        end
        return nil unless pt.kind.named? && (tid = pt.def_id)
        mapped = pt.args.map { |a| Subst.apply(self, a, local) }
        {tid, mapped}
      else
        tid = @def_map.lookup_path(text, primary_ns) ||
              (primary_ns != fallback_ns ? @def_map.lookup_path(text, fallback_ns) : nil) ||
              return nil
        {tid, [] of TyId}
      end
    end

    # Same-size tuples merge element by element and same-key named tuples
    # merge element by key, as the compiler does (`{1, "a"} | {1, true}`
    # is `Tuple(Int32, Bool | String)`). *members* is id-sorted; the merged
    # tuple takes the place of its group's first member, so a named
    # tuple's keys keep that member's order.
    private def merge_tuples(members : Array(TyId)) : Array(TyId)
      return members if members.count { |m| k = self[m].kind; k.tuple? || k.named_tuple? } < 2
      tuples = Hash(Int32, Array(TyId)).new
      named = Hash(Array(String), Array(TyId)).new
      members.each do |m|
        t = self[m]
        if t.kind.tuple?
          (tuples[t.args.size] ||= [] of TyId) << m
        elsif t.kind.named_tuple?
          (named[t.names.sort] ||= [] of TyId) << m
        end
      end
      merged = {} of TyId => TyId
      drop = Set(TyId).new
      tuples.each_value do |g|
        next if g.size < 2
        arity = self[g[0]].args.size
        merged[g[0]] = tuple((0...arity).map { |i| union(g.map { |m| self[m].args[i] }) })
        (1...g.size).each { |i| drop << g[i] }
      end
      named.each_value do |g|
        next if g.size < 2
        order = self[g[0]].names
        merged[g[0]] = named_tuple(order, order.map do |k|
          union(g.map { |m| t = self[m]; t.args[t.names.index!(k)] })
        end)
        (1...g.size).each { |i| drop << g[i] }
      end
      return members if merged.empty?
      members.compact_map { |m| drop.includes?(m) ? nil : (merged[m]? || m) }
    end

    def nilable(id : TyId) : TyId
      union(id, @nil_ty)
    end

    def unknown?(id : TyId) : Bool
      k = self[id].kind
      k.unknown? || k.pending?
    end

    def nil_type?(id : TyId) : Bool
      return false unless nil_id = @nil_def_id
      t = self[id]
      t.kind.named? && t.def_id == nil_id
    end

    # Union members, or the type itself.
    def members(id : TyId) : Array(TyId)
      t = self[id]
      t.kind.union? ? t.args : [id]
    end

    def member_count(id : TyId) : Int32
      t = self[id]
      t.kind.union? ? t.args.size : 1
    end

    def each_member(id : TyId, & : TyId ->) : Nil
      t = self[id]
      if t.kind.union?
        t.args.each { |m| yield m }
      else
        yield id
      end
    end

    # Removes `Nil` from a union (for `not_nil!`, `x.try`, `if x`).
    def without_nil(id : TyId) : TyId
      t = self[id]
      unless t.kind.union?
        return nil_type?(id) ? @no_return : id
      end
      return id unless t.args.any? { |m| nil_type?(m) }
      if t.args.size == 2
        return nil_type?(t.args[0]) ? t.args[1] : t.args[0]
      end
      union(t.args.reject { |m| nil_type?(m) })
    end

    # Formats like the compiler: `Array(String)`, `Int32 | Nil` → `Int32?`.
    def to_s(id : TyId, io : IO) : Nil
      t = self[id]
      case t.kind
      in .unknown?    then io << '?'
      in .no_return?  then io << "NoReturn"
      in .void?       then io << "Void"
      in .pending?    then io << '?'
      in .type_param? then io << t.param
      in .named?
        io << @def_map[t.def_id.not_nil!].full_name
        unless t.args.empty?
          io << '('
          t.args.each_with_index { |a, i| io << ", " if i > 0; to_s(a, io) }
          io << ')'
        end
      in .union?
        if t.args.size == 2
          if nil_type?(t.args[1])
            to_s(t.args[0], io)
            io << '?'
            return
          elsif nil_type?(t.args[0])
            to_s(t.args[1], io)
            io << '?'
            return
          end
        end
        t.args.each_with_index { |a, i| io << " | " if i > 0; to_s(a, io) }
      in .tuple?
        io << "Tuple("
        t.args.each_with_index { |a, i| io << ", " if i > 0; to_s(a, io) }
        io << ')'
      in .named_tuple?
        io << "NamedTuple("
        t.args.each_with_index do |a, i|
          io << ", " if i > 0
          TypeTable.write_named_key(t.names[i], io)
          io << ": "
          to_s(a, io)
        end
        io << ')'
      in .proc?
        io << "Proc("
        t.args.each_with_index do |a, i|
          io << ", " if i > 0
          # A union arg is parenthesised; a nilable union spells all of
          # `X | Nil`, not `X?`.
          if self[a].kind.union?
            io << '('
            self[a].args.each_with_index { |m, j| io << " | " if j > 0; to_s(m, io) }
            io << ')'
          else
            to_s(a, io)
          end
        end
        io << ')'
      in .metaclass?
        inner = self[t.args[0]]
        paren = inner.kind.union?
        io << '(' if paren
        to_s(t.args[0], io)
        io << ')' if paren
        io << ".class"
      end
    end

    # `a` bare, `"a b"` quoted: the key characters Crystal writes unquoted.
    def self.write_named_key(name : String, io : IO) : Nil
      if name.matches?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
        io << name
      else
        name.inspect(io)
      end
    end

    def to_s(id : TyId) : String
      String.build { |io| to_s(id, io) }
    end
  end
end
