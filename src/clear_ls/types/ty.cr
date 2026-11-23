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

  # Structural type. Generic args, union members, tuple elements, and proc
  # params+return all live in `args`; named tuple keys in `names`.
  struct Ty
    getter kind : TyKind
    getter def_id : Semantics::TypeId?
    getter args : Array(TyId)
    getter names : Array(String)
    # TypeParam name.
    getter param : String?

    def initialize(@kind, @def_id = nil, @args = [] of TyId, @names = [] of String, @param = nil)
    end

    def key : {TyKind, Int32, Array(Int32), Array(String), String?}
      {kind, def_id.try(&.value) || -1, args.map(&.value), names, param}
    end
  end

  # Interns types and formats them. One table per DefMap generation.
  class TypeTable
    getter def_map : Semantics::DefMap
    @types = [] of Ty
    @ids = {} of {TyKind, Int32, Array(Int32), Array(String), String?} => TyId

    getter unknown : TyId
    getter no_return : TyId
    getter pending : TyId
    getter void : TyId

    def initialize(@def_map)
      @unknown = intern(Ty.new(TyKind::Unknown))
      @no_return = intern(Ty.new(TyKind::NoReturn))
      @pending = intern(Ty.new(TyKind::Pending))
      @void = intern(Ty.new(TyKind::Void))
    end

    def [](id : TyId) : Ty
      @types[id.value]
    end

    def intern(ty : Ty) : TyId
      @ids[ty.key] ||= begin
        @types << ty
        TyId.new(@types.size - 1)
      end
    end

    def named(def_id : Semantics::TypeId, args = [] of TyId) : TyId
      intern(Ty.new(TyKind::Named, def_id, args))
    end

    # Looks a stdlib/top-level type up by name (`String`, `Int32`, `Nil`).
    def named?(name : String, args = [] of TyId) : TyId?
      @def_map.lookup_path("::#{name}").try { |d| named(d, args) }
    end

    def named!(name : String, args = [] of TyId) : TyId
      named?(name, args) || @unknown
    end

    @aliases = {} of Semantics::TypeId => TyId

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
      return flat.first if flat.size == 1
      flat.sort_by! { |id| {nil_type?(id) ? 1 : 0, id.value} }
      intern(Ty.new(TyKind::Union, args: flat))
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
        g[1..].each { |m| drop << m }
      end
      named.each_value do |g|
        next if g.size < 2
        order = self[g[0]].names
        merged[g[0]] = named_tuple(order, order.map do |k|
          union(g.map { |m| t = self[m]; t.args[t.names.index!(k)] })
        end)
        g[1..].each { |m| drop << m }
      end
      return members if merged.empty?
      members.compact_map { |m| drop.includes?(m) ? nil : (merged[m]? || m) }
    end

    def nilable(id : TyId) : TyId
      union([id, named!("Nil")])
    end

    def unknown?(id : TyId) : Bool
      k = self[id].kind
      k.unknown? || k.pending?
    end

    def nil_type?(id : TyId) : Bool
      t = self[id]
      t.kind.named? && @def_map[t.def_id.not_nil!].full_name == "Nil"
    end

    # Union members, or the type itself.
    def members(id : TyId) : Array(TyId)
      t = self[id]
      t.kind.union? ? t.args : [id]
    end

    # Removes `Nil` from a union (for `not_nil!`, `x.try`, `if x`).
    def without_nil(id : TyId) : TyId
      union(members(id).reject { |m| nil_type?(m) })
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
        non_nil = t.args.reject { |a| nil_type?(a) }
        if non_nil.size == 1 && t.args.size == 2
          to_s(non_nil[0], io)
          io << '?'
        else
          t.args.each_with_index { |a, i| io << " | " if i > 0; to_s(a, io) }
        end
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
