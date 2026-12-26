require "./type_expr"

module ClearLS::Types
  # Candidate methods for a call on a receiver type.
  # `class_method` is true for metaclass-dispatched defs (`def self.x` and
  # `extend`ed module defs) whose `self_type` is unwrapped to the instance type.
  record MethodMatch, site : Semantics::Site, owner : Semantics::TypeId, bindings : Hash(String, TyId), class_method : Bool = false

  # One call argument as seen by the resolver.
  record CallArg, type : TyId, splat : Bool = false, literal : Syntax::Kind? = nil

  # Shape and argument types of a call site.
  record CallSite,
    args : Array(CallArg),
    named : Array({String, CallArg}),
    double_splat : Bool,
    block : Bool

  # Three-valued answer: eliminate a candidate only on proof.
  enum Compatibility
    Compatible
    Unknown
    Incompatible

    def worst(other : Compatibility) : Compatibility
      value >= other.value ? self : other
    end

    def best(other : Compatibility) : Compatibility
      value <= other.value ? self : other
    end
  end

  enum ResolutionKind
    Unique                 # one viable candidate
    MultipleRuntimeTargets # union-typed receiver/arguments dispatch to several
    Ambiguous              # several viable candidates, not enough type evidence
    NameOnly               # methods with this name exist but none fits the call
    Unresolved             # no method with this name
  end

  # A candidate bound to a call: which parameter each argument goes to.
  class CallCandidate
    getter match : MethodMatch
    # `self` for the candidate's signature (receiver instance type).
    getter self_type : TyId
    # Parameter index per positional argument (nil after a splat argument).
    getter arg_params : Array(Int32?)
    # Parameter index per named argument (a double splat collects extras).
    getter named_params : Array(Int32?)
    # Unknown when the call's splat/double-splat arguments hide the arity.
    getter structural : Compatibility
    # Best type compatibility over the call's runtime type combinations.
    property compat = Compatibility::Incompatible
    # Parsed restrictions by parameter index (nil: unrestricted).
    getter restrictions = {} of Int32 => TyId?
    # Argument types of the call (positional, then named).
    property arg_types = [] of TyId
    # Names of the call's named arguments (same order as `named_params`).
    property named_names = [] of String

    def initialize(@match, @self_type, @arg_params, @named_params, @structural)
    end

    def item : Items::Item
      match.site.item
    end

    def signature : Items::Signature?
      item.signature
    end
  end

  struct CallResolution
    getter kind : ResolutionKind
    # Viable candidates (empty for NameOnly / Unresolved).
    getter candidates : Array(CallCandidate)
    # Every method with the call's name on the receiver, for display when
    # nothing fits (unfinished calls).
    getter family : Array(MethodMatch)

    def initialize(@kind, @candidates, @family)
    end

    def self.unresolved : CallResolution
      new(ResolutionKind::Unresolved, [] of CallCandidate, [] of MethodMatch)
    end

    def matches : Array(MethodMatch)
      candidates.map(&.match)
    end
  end

  # Overload resolution: structural argument binding, three-valued type
  # compatibility, bounded specificity ranking.
  #
  # Union-typed arguments are expanded (up to `MAX_COMBOS` combinations) and
  # resolved per combination, like the compiler's runtime dispatch; the
  # winners of every combination are the call's targets. Unknown argument
  # types keep every structurally viable candidate that a definitely
  # matching, at least as specific candidate does not shadow.
  class CallResolver
    MAX_COMBOS       = 16
    MAX_CANDIDATES   = 32
    EMPTY_INT_PARAMS = [] of Int32?

    # Autocasting allowed in `matches` (off for exact-match passes and
    # specificity).
    @cast = true

    # Reports whether a source def's body yields, so a def with no `&block`
    # still accepts a block.
    property yields : Proc(Semantics::Site, Bool)? = nil

    def initialize(@table : TypeTable)
    end

    def map : Semantics::DefMap
      @table.def_map
    end

    # *groups*: candidates per receiver member type (`self` of each group).
    def resolve(groups : Array({TyId, Array(MethodMatch)}), site : CallSite) : CallResolution
      family = groups.flat_map(&.[1])
      return CallResolution.unresolved if family.empty?
      arg_types = site_arg_types(site)
      named_names = site_named_names(site)
      winners = [] of CallCandidate
      all_unique = true
      groups.each do |(self_t, matches)|
        bound = [] of CallCandidate
        limit = Math.min(matches.size, MAX_CANDIDATES)
        limit.times do |i|
          if c = bind(matches[i], self_t, site, arg_types, named_names)
            bound << c
          end
        end
        group_winners, unique = rank(bound, site, arg_types)
        all_unique &&= unique
        winners.concat(group_winners)
      end
      kind = if winners.empty?
               ResolutionKind::NameOnly
             elsif winners.size == 1
               ResolutionKind::Unique
             elsif all_unique
               ResolutionKind::MultipleRuntimeTargets
             else
               ResolutionKind::Ambiguous
             end
      CallResolution.new(kind, winners, family)
    end

    # -- structural binding ---------------------------------------------------------

    private def site_arg_types(site : CallSite) : Array(TyId)
      total = site.args.size + site.named.size
      return EMPTY_ARGS if total == 0
      arr = Array(TyId).new(total)
      site.args.each { |a| arr << a.type }
      site.named.each { |(_, a)| arr << a.type }
      arr
    end

    private def site_named_names(site : CallSite) : Array(String)
      return EMPTY_NAMES if site.named.empty?
      site.named.map(&.[0])
    end

    # Binds arguments to parameters, or nil when the call cannot fit.
    def bind(m : MethodMatch, self_t : TyId, site : CallSite,
             arg_types : Array(TyId)? = nil, named_names : Array(String)? = nil) : CallCandidate?
      c = bind_params(m, self_t, site) || return nil
      c.arg_types = arg_types || site_arg_types(site)
      c.named_names = named_names || site_named_names(site)
      c
    end

    private def bind_params(m : MethodMatch, self_t : TyId, site : CallSite) : CallCandidate?
      sig = m.site.item.signature
      unless sig
        arg_params = site.args.empty? ? EMPTY_INT_PARAMS : Array(Int32?).new(site.args.size, nil)
        named_params = site.named.empty? ? EMPTY_INT_PARAMS : Array(Int32?).new(site.named.size, nil)
        return CallCandidate.new(m, self_t, arg_params, named_params, Compatibility::Unknown)
      end
      params = sig.params
      structural = Compatibility::Compatible
      # A block parameter makes the block mandatory on a def; without one a
      # block is an error. A compiler fact whose exported body yields, or a
      # source def whose body yields, is the same (`delegate`'s forwarding
      # overload has the plain one's header and no `&block`): it needs a
      # block and cannot be called without one. Macro blocks are optional
      # and always accepted (a macro may use `&block`, `{{ yield }}`, or
      # ignore a passed block).
      unless m.site.item.kind.macro?
        block_p = params.index(&.kind.block?)
        if site.block
          return nil unless block_p || fact_yields?(m.site.item) || source_yields?(m.site)
        else
          return nil if block_p || fact_yields?(m.site.item)
        end
      end

      splat_idx = params.index(&.kind.splat?)
      pos_limit = splat_idx || params.size
      splat_named = splat_idx && params[splat_idx].name ? splat_idx : nil
      dsplat = params.index(&.kind.double_splat?)

      bound_mask = 0_u64
      bound_set = params.size > 64 ? Set(Int32).new : nil
      arg_params = site.args.empty? ? EMPTY_INT_PARAMS : Array(Int32?).new(site.args.size)
      next_pos = 0
      hidden_positional = false
      site.args.each do |a|
        if a.splat || hidden_positional
          # `*xs`: unknown count from here on.
          hidden_positional = true
          structural = Compatibility::Unknown
          arg_params << nil
          next
        end
        while next_pos < pos_limit && !params[next_pos].kind.positional?
          next_pos += 1
        end
        if next_pos < pos_limit
          arg_params << next_pos
          if bs = bound_set
            bs << next_pos
          else
            bound_mask |= 1_u64 << next_pos
          end
          next_pos += 1
        elsif splat_named
          arg_params << splat_named
        else
          return nil
        end
      end

      named_params = site.named.empty? ? EMPTY_INT_PARAMS : Array(Int32?).new(site.named.size)
      site.named.each do |(name, _)|
        idx = params.index { |p| p.kind.positional? && p.call_name == name }
        if idx
          already = if bs = bound_set
                      bs.includes?(idx)
                    else
                      (bound_mask & (1_u64 << idx)) != 0
                    end
          return nil if already && !hidden_positional
          if bs = bound_set
            bs << idx
          else
            bound_mask |= 1_u64 << idx
          end
          named_params << idx
        elsif dsplat
          named_params << dsplat
        else
          return nil
        end
      end

      params.each_with_index do |p, i|
        next unless p.kind.positional? && p.default.nil?
        is_bound = if bs = bound_set
                     bs.includes?(i)
                   else
                     (bound_mask & (1_u64 << i)) != 0
                   end
        next if is_bound
        # Could still come from `*xs` (positional) or `**opts` (by name).
        named_only = splat_idx && i > splat_idx
        if site.double_splat || (hidden_positional && !named_only)
          structural = Compatibility::Unknown
        else
          return nil
        end
      end
      CallCandidate.new(m, self_t, arg_params, named_params, structural)
    end

    # -- ranking --------------------------------------------------------------------

    # Winners over all argument type combinations, and whether every
    # combination had exactly one definite winner.
    private def rank(cands : Array(CallCandidate), site : CallSite, arg_types : Array(TyId)) : {Array(CallCandidate), Bool}
      return {cands, false} if cands.empty?
      winners = [] of CallCandidate
      unique = true
      each_combo(arg_types) do |types|
        # A candidate the arguments fit without autocasting wins over those
        # that need a cast (`f(x : Int64)` vs `f(x)` with `1` picks `f(x)`);
        # several cast-only fits stay ambiguous, like the compiler's error.
        comps = viable(cands, site, types, cast: false)
        comps = viable(cands, site, types, cast: true) unless comps.any?(&.[1].compatible?)
        kept = comps.reject do |(c, _)|
          comps.any? do |(d, dk)|
            d != c && ((dk.compatible? && shadows?(d, c, cands, site)) || overrides?(d, c, cands, site))
          end
        end
        kept.each do |(c, k)|
          c.compat = c.compat.best(k)
          winners << c unless winners.includes?(c)
        end
        unique = false unless kept.size == 1 && kept[0][1].compatible?
      end
      # Declaration order, not combination order.
      winners.sort_by! { |c| cands.index!(c) } if winners.size > 1
      {winners, unique}
    end

    private def viable(cands : Array(CallCandidate), site : CallSite, types : Array(TyId), cast : Bool) : Array({CallCandidate, Compatibility})
      without_cast(!cast) do
        cands.compact_map do |c|
          k = compat(c, site, types)
          k.incompatible? ? nil : {c, k}
        end
      end
    end

    private def without_cast(off : Bool = true, &)
      saved = @cast
      @cast = false if off
      begin
        yield
      ensure
        @cast = saved
      end
    end

    # A compiler fact has no `&block` parameter even when the code the
    # compiler generated yields (`delegate`'s block-forwarding overload), so
    # a call with a block still binds it.
    private def fact_yields?(item : Items::Item) : Bool
      item.origin.compiler? && item.fact_body.try { |b| Syntax::Scan.contains_keyword?(b, "yield") } || false
    end

    # A source def can accept a block without declaring `&block`: ask the
    # oracle whether the def's body yields.
    private def source_yields?(site : Semantics::Site) : Bool
      site.item.origin.source? && @yields.try(&.call(site)) || false
    end

    # Does definite candidate *d* hide *c*: at least as specific, and
    # strictly more specific or earlier (nearer ancestor: an override)?
    private def shadows?(d : CallCandidate, c : CallCandidate, order : Array(CallCandidate), site : CallSite) : Bool
      return false unless at_least_as_specific?(d, c, site)
      !at_least_as_specific?(c, d, site) || order.index!(d) < order.index!(c)
    end

    # *d* redefines *c* in a nearer ancestor with the same restrictions
    # (an override or an abstract def's implementation): whatever the
    # argument types, *c* is never called.
    private def overrides?(d : CallCandidate, c : CallCandidate, order : Array(CallCandidate), site : CallSite) : Bool
      return false unless d.match.owner != c.match.owner && order.index!(d) < order.index!(c)
      at_least_as_specific?(d, c, site) && at_least_as_specific?(c, d, site)
    end

    # Every argument's restriction in *a* is within *b*'s (no restriction is
    # the widest).
    private def at_least_as_specific?(a : CallCandidate, b : CallCandidate, site : CallSite) : Bool
      params_at_least_as_specific?(a, a.arg_params, b, b.arg_params) &&
        params_at_least_as_specific?(a, a.named_params, b, b.named_params)
    end

    private def params_at_least_as_specific?(
      a : CallCandidate, pa_list : Array(Int32?),
      b : CallCandidate, pb_list : Array(Int32?),
    ) : Bool
      n = Math.min(pa_list.size, pb_list.size)
      n.times do |i|
        rb = pb_list[i].try { |pi| restriction(b, pi) }
        next if rb.nil?
        ra = pa_list[i].try { |pi| restriction(a, pi) }
        return false if ra.nil?
        ok = without_cast do
          all_ok = true
          @table.each_member(ra) do |m|
            unless matches(m, rb, nil).compatible?
              all_ok = false
              break
            end
          end
          all_ok
        end
        return false unless ok
      end
      true
    end

    # Yields argument type combinations: union members expanded when bounded.
    private def each_combo(all : Array(TyId), & : Array(TyId) ->) : Nil
      count = 1
      all.each do |t|
        n = @table.member_count(t)
        if n > 1
          count *= n
          if count > MAX_COMBOS
            yield all
            return
          end
        end
      end
      if count == 1
        yield all
        return
      end
      result = [[] of TyId]
      all.each do |t|
        opts = @table.members(t)
        result = result.flat_map { |prefix| opts.map { |o| prefix + [o] } }
      end
      result.each { |combo| yield combo }
    end

    # Compatibility of *c* with one type combination.
    def compat(c : CallCandidate, site : CallSite, types : Array(TyId)) : Compatibility
      result = c.structural
      c.arg_params.each_with_index do |pi, i|
        next unless pi
        r = restriction(c, pi) || next
        result = result.worst(matches(types[i], r, site.args[i].literal))
        return result if result.incompatible?
      end
      c.named_params.each_with_index do |pi, i|
        next unless pi
        next if c.signature.try { |s| s.params[pi].kind.double_splat? }
        r = restriction(c, pi) || next
        result = result.worst(matches(types[site.args.size + i], r, site.named[i][1].literal))
        return result if result.incompatible?
      end
      result
    end

    # Type parameter names visible in a method's signature: the owner's own
    # type params, the method's `forall` free vars, plus any inherited generic
    # type params present in *bindings* (e.g. `include Queryable(User)` making
    # `T` visible in both macro-emitted and hand-written defs of the includer),
    # without shadowing a type directly declared on *owner_id*.
    def self.signature_tparams(
      map : Semantics::DefMap,
      table : TypeTable,
      owner_id : Semantics::TypeId,
      sig : Items::Signature,
      bindings : Hash(String, TyId),
    ) : Array(String)
      owner = map[owner_id]
      tparams = owner.type_params + sig.free_vars
      bindings.each do |k, v|
        next if table.unknown?(v)
        next if tparams.includes?(k)
        next if owner.types.has_key?(k)
        tparams << k
      end
      tparams
    end

    # Parsed restriction of parameter *pi* with the receiver's generic
    # bindings applied; nil when unrestricted. A class method called on a
    # bare generic (`Set.new([1])`) leaves the receiver's own params free:
    # the arguments bind them, so `Indexable(T)` fits any Indexable.
    def restriction(c : CallCandidate, pi : Int32) : TyId?
      c.restrictions.fetch(pi) do
        c.restrictions[pi] = begin
          sig = c.signature.not_nil!
          text = sig.params[pi].restriction
          if text
            tparams = CallResolver.signature_tparams(map, @table, c.match.owner, sig, c.match.bindings)
            t = TypeExprParser.parse(text, @table, c.match.owner, tparams, c.self_type)
            bindings = free_owner_params(c, sig) || c.match.bindings
            unless sig.free_vars.empty?
              bindings = bindings.reject { |k, _| sig.free_vars.includes?(k) }
            end
            Subst.apply(@table, t, bindings)
          end
        end
      end
    end

    # Bindings without the receiver's own type params, for a class method
    # (or constructor) of the receiver's type called on it bare; nil for
    # other calls.
    private def free_owner_params(c : CallCandidate, sig : Items::Signature) : Hash(String, TyId)?
      return nil unless sig.receiver || c.match.class_method || c.item.name == "initialize"
      st = @table[c.self_type]
      return nil unless st.kind.named? && st.args.empty? && st.def_id == c.match.owner
      params = map[c.match.owner].type_params
      return nil if params.empty?
      c.match.bindings.reject { |k, _| params.includes?(k) }
    end

    # `matches` without autocasting: the value already has the
    # restriction's type (summaries bind such params to the argument type).
    def matches_exactly(actual : TyId, restriction : TyId) : Compatibility
      without_cast { matches(actual, restriction, nil) }
    end

    # Does a value of type *actual* satisfy *restriction*?
    def matches(actual : TyId, restriction : TyId, literal : Syntax::Kind?) : Compatibility
      return Compatibility::Unknown if @table.unknown?(actual) || @table.unknown?(restriction)
      a = @table[actual]
      r = @table[restriction]
      return Compatibility::Compatible if a.kind.no_return? || r.kind.type_param?
      if r.kind.union?
        return r.args.reduce(Compatibility::Incompatible) { |acc, m| acc.best(matches(actual, m, literal)) }
      end
      if a.kind.union?
        all_compat = true
        all_incompat = true
        a.args.each do |m|
          k = matches(m, restriction, literal)
          all_compat = false unless k.compatible?
          all_incompat = false unless k.incompatible?
          return Compatibility::Unknown if !all_compat && !all_incompat
        end
        return Compatibility::Compatible if all_compat
        return Compatibility::Incompatible if all_incompat
        return Compatibility::Unknown
      end
      # Autocasting (skipped in exact passes): numbers, and `:sym` literals
      # to enums.
      if @cast && r.kind.named? && a.kind.named?
        return Compatibility::Compatible if autocast?(a, r, literal)
        return Compatibility::Compatible if literal.try(&.symbol_node?) && map[r.def_id.not_nil!].kind.enum?
      end
      case r.kind
      when .named?
        rid = r.def_id.not_nil!
        return Compatibility::Compatible if map[rid].full_name == "Object" || (a.kind.metaclass? && map[rid].full_name == "Class")
        aid = def_of(a) || return Compatibility::Incompatible
        nominal(aid, a.kind.named? ? a.args : EMPTY_ARGS, rid, r.args)
      when .metaclass?
        return Compatibility::Incompatible unless a.kind.metaclass?
        matches(a.args[0], r.args[0], nil)
      when .tuple?
        return Compatibility::Incompatible unless a.kind.tuple?
        return Compatibility::Incompatible unless a.args.size == r.args.size
        acc = Compatibility::Compatible
        a.args.size.times do |i|
          acc = acc.worst(matches(a.args[i], r.args[i], nil))
          return acc if acc.incompatible?
        end
        acc
      when .named_tuple?
        a.kind.named_tuple? ? Compatibility::Unknown : Compatibility::Incompatible
      when .proc?
        a.kind.proc? ? Compatibility::Compatible : Compatibility::Incompatible
      else
        Compatibility::Unknown
      end
    end

    private def nominal(aid : Semantics::TypeId, aargs : Array(TyId), rid : Semantics::TypeId, rargs : Array(TyId)) : Compatibility
      if aid == rid
        return Compatibility::Compatible if rargs.empty? || aargs.empty?
        return Compatibility::Unknown unless aargs.size == rargs.size
        acc = Compatibility::Compatible
        aargs.size.times do |i|
          acc = acc.worst(matches(aargs[i], rargs[i], nil))
          return acc if acc.incompatible?
        end
        return acc
      end
      return Compatibility::Incompatible unless map.ancestors(aid).includes?(rid)
      # Mapping generic args through ancestors is not modelled.
      rargs.all? { |x| @table[x].kind.type_param? } ? Compatibility::Compatible : Compatibility::Unknown
    end

    # Nominal type of a structural type (`{Int32}` is a `Tuple`).
    private def def_of(t : Ty) : Semantics::TypeId?
      case t.kind
      when .named?     then t.def_id
      when .metaclass? then map.lookup_path("::Class")
      else                  Types.structural_def(map, t)
      end
    end

    # Number autocasting (autocasting.md, checked against Crystal 1.22):
    # an integer literal casts to any integer or float type, a float
    # literal only to floats (the literal's value is not checked: an
    # out-of-range literal is a compile error that the compiler reports).
    # Other number expressions cast only where no precision is lost:
    # integers to wider integers that hold every value and to floats with
    # enough mantissa, Float32 to Float64.
    def autocast?(a : Ty, r : Ty, literal : Syntax::Kind?) : Bool
      return false if a.def_id == r.def_id
      from = NUMBER_RANKS[map[a.def_id.not_nil!].full_name]? || return false
      to = NUMBER_RANKS[map[r.def_id.not_nil!].full_name]? || return false
      if literal
        return true if literal.integer?
        return to[0] == :float if literal.float_node?
      end
      fk, fbits = from
      tk, tbits = to
      case {fk, tk}
      when {:float, :float} then fbits < tbits
      when {:float, _}      then false
      when {_, :float}      then fbits < (tbits == 32 ? 24 : 53)
      when {:uint, :int}    then fbits < tbits
      when {:int, :uint}    then false
      else                       fbits < tbits
      end
    end

    NUMBER_RANKS = {
      "Int8" => {:int, 8}, "Int16" => {:int, 16}, "Int32" => {:int, 32}, "Int64" => {:int, 64}, "Int128" => {:int, 128},
      "UInt8" => {:uint, 8}, "UInt16" => {:uint, 16}, "UInt32" => {:uint, 32}, "UInt64" => {:uint, 64}, "UInt128" => {:uint, 128},
      "Float32" => {:float, 32}, "Float64" => {:float, 64},
    }
  end
end
