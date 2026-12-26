module ClearLS::Types
  # One `T.new` overload: a `def self.new` of T or a superclass, or the
  # `new` the compiler generates from an `initialize` (with the same
  # params, `@x` read as `x`). The `new()` of a type without any
  # `initialize` has no site.
  record Constructor, site : Semantics::Site?, owner : Semantics::TypeId do
    def generated? : Bool
      s = site
      s.nil? || s.item.name == "initialize"
    end

    def private? : Bool
      site.try(&.item.visibility.private?) || false
    end

    def params : Array(Items::Param)
      site.try(&.item.signature.try(&.params)) || [] of Items::Param
    end

    # As called: `new(x : Int32)`, `new(s : String) : String`.
    def call_signature : String
      sig = site.try(&.item.signature)
      return "new()" unless sig
      "new#{generated? ? Constructors.as_new(sig) : sig}"
    end
  end

  # The constructors of a type:
  #
  # 1. the `self.new` defs of T and its superclasses (class methods of
  #    included modules are not inherited);
  # 2. one generated `new` per `initialize` of the nearest ancestor that
  #    has one (a subclass's own `initialize` hides its parent's), unless
  #    a `self.new` with the same params, at least as near, replaces it;
  # 3. `new()` when no ancestor has an `initialize`, unless a `self.new`
  #    without params replaces it.
  module Constructors
    def self.of(map : Semantics::DefMap, id : Semantics::TypeId) : Array(Constructor)
      chain = [] of Semantics::TypeId
      cur = id.as(Semantics::TypeId?)
      while (c = cur) && !chain.includes?(c)
        chain << c
        cur = map.superclass(c)
      end
      customs = [] of {Constructor, Int32}
      chain.each_with_index do |c, depth|
        defs(map, c, "self.new").each { |s| customs << {Constructor.new(s, c), depth} }
      end
      inits, init_depth = nearest_initializers(map, chain)
      generated = inits.map { |(s, owner)| Constructor.new(s, owner) }
      generated << Constructor.new(nil, id) if inits.empty?
      result = [] of Constructor
      customs.each do |(ctor, depth)|
        # A nearer generated `new` with the same params replaces it.
        next if depth > init_depth && generated.any? { |g| same_params?(g.params, ctor.params) }
        result << ctor
      end
      generated.each do |g|
        next if customs.any? { |(ctor, depth)| depth <= init_depth && same_params?(ctor.params, g.params) }
        result << g
      end
      result
    end

    # The `initialize` defs of the nearest class in *chain* that has one
    # (its own or from an included module), with their owners, and that
    # class's depth.
    private def self.nearest_initializers(map : Semantics::DefMap, chain : Array(Semantics::TypeId)) : {Array({Semantics::Site, Semantics::TypeId}), Int32}
      chain.each_with_index do |c, depth|
        inherited = chain[depth + 1]?.try { |sup| map.ancestors(sup) } || [] of Semantics::TypeId
        (map.ancestors(c) - inherited).each do |a|
          sites = defs(map, a, "initialize")
          return {sites.map { |s| {s, a} }, depth} unless sites.empty?
        end
      end
      {[] of {Semantics::Site, Semantics::TypeId}, chain.size}
    end

    # Defs named *key* in *id*, without those a later one with the same
    # params redefines (reopened classes).
    private def self.defs(map : Semantics::DefMap, id : Semantics::TypeId, key : String) : Array(Semantics::Site)
      sites = (map[id].members[key]? || return [] of Semantics::Site).select(&.item.kind.def?)
      sites.reject { |s| sites.any? { |o| o != s && same_params?(o.item.signature.try(&.params), s.item.signature.try(&.params)) && Infer.declared_after?(o, s) } }
    end

    # A match of a `new` call that is the `new` generated from an
    # `initialize` (resolution lists those as the `initialize` def).
    def self.generated?(m : MethodMatch) : Bool
      m.site.item.name == "initialize" && m.site.item.signature.try(&.receiver).nil?
    end

    # The signature of the `new` generated from an `initialize`: params
    # as named arguments call them (`@x` → `x`).
    def self.as_new(sig : Items::Signature) : Items::Signature
      sig.copy_with(params: sig.params.map { |p| p.copy_with(name: p.name.try(&.lchop("@@").lchop('@'))) })
    end

    # Same overload for the compiler: param kinds, restrictions, which
    # ones have defaults, and the names of named-only params.
    def self.same_params?(a : Array(Items::Param)?, b : Array(Items::Param)?) : Bool
      return true if a.nil? && b.nil?
      return a ? a.empty? : b.not_nil!.empty? if a.nil? || b.nil?
      return false unless a.size == b.size
      splat = a.index(&.kind.splat?)
      a.size.times do |i|
        x, y = a[i], b[i]
        return false unless x.kind == y.kind && x.restriction == y.restriction && x.default.nil? == y.default.nil? &&
                            (splat.nil? || i <= splat || x.call_name == y.call_name)
      end
      true
    end
  end
end
