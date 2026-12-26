require "../hir"
require "../flow"
require "../workspace/index"
require "../base/cooperative"
require "./type_expr"
require "./call_resolver"
require "./summaries"

module ClearLS::Types
  # Where a def lives, for return-type parsing and `self`.
  record DefContext, ns : Semantics::TypeId, self_type : TyId, type_params : Array(String)

  # Immutable cached output of `Infer#run` (stored in `IDE::Typing#@results`).
  # Carries only queryable results so transient CFG/worklist/solver state,
  # CST/source references, and closures are eligible for GC as soon as
  # inference finishes.
  class InferResult
    getter types : Hash(HIR::ExprId, TyId)
    getter binding_types : Hash(HIR::BindingId, TyId)
    getter dead_binding_types : Hash(HIR::BindingId, TyId)
    getter resolutions : Hash(HIR::ExprId, CallResolution)
    getter builtin_calls : Set(HIR::ExprId)
    getter return_type : TyId
    getter ctx : DefContext

    def initialize(
      @table : TypeTable,
      @ctx : DefContext,
      @types : Hash(HIR::ExprId, TyId),
      @binding_types : Hash(HIR::BindingId, TyId),
      @dead_binding_types : Hash(HIR::BindingId, TyId),
      @resolutions : Hash(HIR::ExprId, CallResolution),
      @builtin_calls : Set(HIR::ExprId),
      @return_type : TyId,
    )
    end

    def type_of(id : HIR::ExprId) : TyId
      @types[id]? || @table.unknown
    end

    # Join of every type assigned to *b* in this body.
    def binding_type(b : HIR::BindingId) : TyId
      @binding_types[b]? || @dead_binding_types[b]? || @table.unknown
    end

    def builtin_typed?(id : HIR::ExprId) : Bool
      @builtin_calls.includes?(id)
    end

    # The `initialize` overloads a `Foo.new(...)` reaches through
    # generated constructors (nil for other calls).
    def initialize_resolution(call : HIR::Expr) : CallResolution?
      return nil unless call.name == "new"
      res = @resolutions[call.id]? || return nil
      inits = res.candidates.select(&.item.name.== "initialize")
      return nil if inits.empty?
      CallResolution.new(res.kind, inits, res.family.select(&.site.item.name.== "initialize"))
    end

    # The type a call gets from this def's body when it is narrower than
    # its return annotation; nil otherwise.
    def narrowed_return(site : Semantics::Site, owner : Semantics::TypeId) : TyId?
      Infer.narrowed_return(@table, @ctx, @return_type, site, owner)
    end
  end

  # Flow-sensitive local type inference over one body.
  #
  # Forward dataflow on the body's `Flow::CFG`: the state is an environment
  # `HIR::BindingId → TyId` per block entry, solved with a worklist in
  # reverse postorder. Joins union the incoming types; a binding missing on
  # one incoming path was not yet assigned there and becomes nilable
  # (Crystal semantics). Branch edges refine locals (truthiness, `nil?`,
  # `is_a?`); an edge whose refinement leaves a local with no possible type
  # is infeasible. Expressions of type NoReturn (a `raise`, a call declared
  # `: NoReturn`, an `if` whose branches all return) end the reachable part
  # of their block.
  #
  # Unreachable code (after `return`, ...) is analysed afterwards in a
  # separate pass, starting from the state of the code it follows, so
  # editing it still gets completion; it never flows into reachable code.
  #
  # Block args are typed from the called method's block restriction or
  # yield summary when the closure body is entered.
  #
  # Sources of types: literals, `T.new` (and `T.new` overloads with declared
  # return types), parameter restrictions, defaults, `as`/`uninitialized`,
  # declared return types of resolved methods (with generic substitution
  # from the receiver), ivar declarations, and accessor macros.
  #
  # Unknown stays Unknown: no guessing from names.
  class Infer
    getter types : Hash(HIR::ExprId, TyId)
    getter binding_types : Hash(HIR::BindingId, TyId)
    getter ctx : DefContext
    # Types of `yield` arguments seen in this body, per position.
    getter yield_types = [] of Array(TyId)
    # Join of the `with x yield` receivers in this body.
    getter with_self : TyId? = nil

    MAX_UNION = 8
    # Times a block's entry state may change before changed bindings widen
    # to unknown.
    MAX_VISITS = 8

    alias Env = Hash(HIR::BindingId, TyId)

    # Loads a def's source (body lowering for yield summaries). Provided by
    # the caller; returns nil when the file cannot be read.
    alias SourceLoader = Proc(Semantics::Site, Syntax::Node?)
    alias MacroExpander = Proc(Semantics::Site, Syntax::Node, FileId?, Set(String), TyId, String?)
    # Expands inline macro templates inside a regular `method_def` body for a
    # concrete receiver scope: (def site, def CST node, defining owner ns,
    # instance scope TyId, optional generic/free-var bindings) → expanded
    # `def ... end` text, or nil on failure / budget cap.
    alias DefBodyExpander = Proc(Semantics::Site, Syntax::Node, Semantics::TypeId, TyId, Hash(String, TyId)?, String?)
    property source_loader : SourceLoader? = nil
    # Remaining depth for nested summaries (yield types of called methods).
    property summary_depth = 1
    # Shared summary cache (one per Typing). Without one, unannotated
    # returns stay unknown.
    property summaries : Summaries? = nil
    # Types for unrestricted params by index in the def's signature, from
    # the call being summarised.
    property param_args = [] of TyId
    # Binding-order parameter indices omitted at the call site (in `@summarising`
    # mode) whose defaults should bind their parameter.
    property omitted_params : Set(Int32)? = nil
    # Type of `yield` in this body: the caller's block value (summaries
    # for one call site), else unknown.
    property yield_value : TyId? = nil
    # Inferring a def for a summary (not a body the user is editing).
    property summarising = false
    # File the body belongs to (expansion cache keys, `__FILE__`).
    property file : FileId? = nil
    # Expands a macro call for value typing: (macro site, caller's call
    # CST node, caller file, caller local names, caller ns) → expansion
    # text, or nil on failure. Owned by `IDE::Typing` (caches, file
    # access); nil disables expansion.
    property macro_expander : MacroExpander? = nil
    property def_body_expander : DefBodyExpander? = nil

    @env = {} of HIR::BindingId => TyId

    getter! cfg : Flow::CFG
    # Block entry states: reachable blocks, then unreachable ones (second pass).
    @in = {} of Int32 => Env
    # State at each analysed block's end, also when its end is unreachable
    # (rescue dispatch and dead code start from it).
    @end_env = {} of Int32 => Env
    # Blocks whose end is reachable.
    @live_out = Set(Int32).new
    @visits = Hash(Int32, Int32).new(0)
    @pending = [] of Bool
    @rank = [] of Int32
    @by_rank = [] of Int32
    @main_pass = true
    # Consumer of each expression's value (`HIR` parent).
    @parent = {} of HIR::ExprId => HIR::ExprId
    # Calls typed by a built-in rule with no declaration to show (number
    # operators from macros, `Proc#call`).
    @builtin_calls = Set(HIR::ExprId).new

    def initialize(@body : HIR::Body, @ctx : DefContext, @table : TypeTable)
      @types = {} of HIR::ExprId => TyId
      @binding_types = {} of HIR::BindingId => TyId
    end

    @dead_binding_types = {} of HIR::BindingId => TyId
    # Non-unknown parameter types seeded before dataflow (kept across
    # `reset_solution` and `final_binding_types` without Unknown seeds).
    @seeded_binding_types = {} of HIR::BindingId => TyId
    # Parameter bindings eligible to take their evaluated default type.
    @default_bind_set = Set(HIR::BindingId).new

    def map : Semantics::DefMap
      @table.def_map
    end

    # Whether the call *id* took its type from a built-in rule instead of
    # a declaration (`1 + 2`, `proc.call`).
    def builtin_typed?(id : HIR::ExprId) : Bool
      @builtin_calls.includes?(id)
    end

    def run : self
      @cfg = Flow::Builder.build(@body, map.flags)
      @body.exprs.each do |e|
        e.receiver.try { |r| @parent[r] = e.id }
        e.children.each { |c| @parent[c] = e.id }
        e.named_args.each { |(_, v)| @parent[v] = e.id }
        e.block.try { |b| @parent[b] = e.id }
        e.type_ofs.each { |t| @parent[t] = e.id }
      end
      seed_params
      find_captured
      start = @env.dup
      solve(start)
      unless @captured.empty?
        # Captured locals: re-solve with the joins of the first pass as
        # their type everywhere (assignments seen later now count before).
        @captured.each { |b| (t = @binding_types[b]?) && (@captured_types[b] = t) }
        reset_solution
        solve(start.dup)
      end
      @main_pass = false
      @reached = @in.keys.to_set
      solve_dead
      final_binding_types
      self
    end

    # Clears per-solve state for a second solve of the same body (types
    # and resolutions are overwritten by it).
    private def reset_solution : Nil
      @in.clear
      @end_env.clear
      @live_out.clear
      @visits.clear
      @reentries.clear
      @jump_values.clear
      @yield_types.clear
      @with_self = nil
      @binding_types = @seeded_binding_types.dup
    end

    # Locals of this body used inside a proc literal or a captured block
    # (closures.md): their type is the join of every assignment anywhere,
    # and they are never narrowed (the closure may run at any time).
    @captured = Set(HIR::BindingId).new
    # Join of all assignments so far, per captured local.
    @captured_types = {} of HIR::BindingId => TyId

    private def find_captured : Nil
      capturing_blocks = {} of HIR::ExprId => HIR::ScopeId
      @body.exprs.each do |e|
        next unless e.kind.block?
        owner = cfg.closure_owner[e.id]?.try { |o| @body.expr(o) } || next
        next unless owner.kind.proc_literal? || capturing_call?(owner)
        capturing_blocks[e.id] = e.scope
      end
      return if capturing_blocks.empty?
      @body.exprs.each do |x|
        next unless x.kind.local_ref?
        b = x.binding || next
        next if @captured.includes?(b)
        cur = @parent[x.id]?
        while c = cur
          if own = capturing_blocks[c]?
            unless k_in_scope?(b, own)
              @captured << b
              break
            end
          end
          cur = @parent[c]?
        end
      end
    end

    # A call whose block parameter is captured (`def f(&block)` without
    # `yield`): every candidate stores the block rather than yielding.
    private def capturing_call?(call : HIR::Expr) : Bool
      return false unless call.kind.call? && call.block
      name = call.name || return false
      # Cheap pre-check: some def with this name has a named `&block`
      # param (most block calls go to methods that yield).
      return false unless capturing_name?(name)
      cands = resolve_call(call).candidates
      !cands.empty? && cands.all? do |c|
        sig = c.match.site.item.signature || next false
        bp = sig.params.find(&.kind.block?) || next false
        !bp.name.nil? && !yields?(c.match.site)
      end
    end

    # Counts how many times a DefMap's capturing-name set was computed.
    @@capturing_names_rebuilds = Atomic(Int64).new(0_i64)

    def self.capturing_names_rebuilds : Int64
      @@capturing_names_rebuilds.get
    end

    private def capturing_name?(name : String) : Bool
      names = map.capturing_names ||= begin
        @@capturing_names_rebuilds.add(1)
        set = Set(String).new
        map.types.each do |info|
          info.members.each do |key, sites|
            sites.each do |site|
              sig = site.item.signature || next
              if sig.params.any? { |p| p.kind.block? && !p.name.nil? }
                set << key.lchop("self.")
                break
              end
            end
          end
        end
        set
      end
      names.includes?(name)
    end

    # By file, item range and fact index (macro-generated and compiler
    # items can share a start, and facts from one `{% for %}` share a start
    # with different bodies).
    @yields_cache = {} of {Int32, TextRange, UInt32} => Bool

    # By receiver type and member key (`#overridden_below?`).
    @overridden_below = {} of {Semantics::TypeId, String} => Bool

    private def yields?(site : Semantics::Site) : Bool
      @yields_cache[{site.file.value.to_i32, site.item.range, site.item.fact_key}] ||= begin
        node = @source_loader.try(&.call(site))
        node ? def_has_yield?(node) : true
      end
    end

    # Walks *node*'s CST for a `yield` expression (or `with x yield` when
    # `with_recv: true`), skipping nested defs/types, comments, and strings.
    # Plain `{% if %}` branches are walked through `Tree#macro_branch`;
    # opaque `macro_content` (e.g. `{% for %}`) falls back to a word check.
    private def def_has_yield?(node : Syntax::Node, *, with_recv : Bool = false) : Bool
      found = false
      node.walk do |n|
        next false if found
        if n != node && (n.kind.method_def? || n.kind.macro_def? || n.kind.class_def? || n.kind.struct_def? || n.kind.module_def?)
          next false
        end
        if n.kind.yield?
          if !with_recv || !n.field(Syntax::Field::With).nil?
            found = true
            next false
          end
        elsif n.kind.expressions? && (branch = n.tree.macro_branch(n))
          if def_has_yield?(branch.root, with_recv: with_recv)
            found = true
            next false
          end
          next false
        elsif n.kind.macro_content?
          text = n.text
          matched = with_recv ? (Syntax::Scan.contains_keyword?(text, "with") && Syntax::Scan.contains_keyword?(text, "yield")) : Syntax::Scan.contains_keyword?(text, "yield")
          if matched
            found = true
            next false
          end
          next false
        end
        true
      end
      found
    end

    # Joins of every value assigned to each binding, taken from one final
    # replay of each analysed block, so values from earlier (not yet
    # converged) worklist iterations do not leak in.
    private def final_binding_types : Nil
      @binding_types = @seeded_binding_types.dup
      @dead_binding_types.clear
      @collecting = true
      cfg.blocks.each do |b|
        entry = @in[b.id.value]? || next
        @collecting_live = @reached.includes?(b.id.value)
        replay(b, entry) { false }
      end
    ensure
      @collecting = false
    end

    @collecting = false
    # Whether the block `final_binding_types` replays is reachable.
    @collecting_live = true

    # Tuple values of `return a, b` (the jump itself has type NoReturn).
    @jump_values = {} of HIR::ExprId => TyId

    private def source_value(x : HIR::ExprId) : TyId
      k = @body.expr(x).kind
      (k.return? || k.break? || k.next?) ? (@jump_values[x]? || nil_t) : operand(x)
    end

    # Joined type of every value the body returns (unknown when any path's
    # value is unknown); NoReturn when no path returns.
    MACRO_KINDS = {Syntax::Kind::MacroIf, Syntax::Kind::MacroUnless, Syntax::Kind::MacroFor,
                   Syntax::Kind::MacroExpression, Syntax::Kind::MacroStatement,
                   Syntax::Kind::MacroVerbatim, Syntax::Kind::MacroBegin}

    # Does the body contain macro code (`{% for %}`, `{{ }}`) that lowering
    # keeps opaque and that returns? A summary of the remaining code would
    # miss those values (`Range#bsearch` returns from a `{% for %}`).
    def opaque_macros? : Bool
      src = @source || return false
      # `{% if flag?(...) %}` / `{% unless %}` blocks: the value returned
      # inside is a platform variant of the code around it; summarising
      # without it is a best effort. Loops and expansions generate code.
      @body.exprs.any? do |x|
        x.kind.missing? && x.syntax.in?(MACRO_KINDS) && !x.syntax.macro_if? && !x.syntax.macro_unless? &&
          Syntax::Scan.contains_keyword?(src.byte_slice(x.range.start, x.range.size), "return")
      end
    end

    def return_type : TyId
      srcs = cfg.returns.select { |s| @live_out.includes?(s.block.value) }
      return @table.no_return if srcs.empty?
      ts = srcs.map { |s| s.expr.try { |x| source_value(x) } || nil_t }
      union_or_unknown(ts)
    end

    # Extracts an immutable `InferResult` holding only queryable outputs so
    # this transient solver (CFG, worklist, caches, CST/source references,
    # and closures) can be collected once `run` completes.
    def to_result : InferResult
      InferResult.new(@table, @ctx, @types, @binding_types, @dead_binding_types, @resolutions, @builtin_calls, return_type)
    end

    # The type a call gets from this def's body when it is narrower than
    # its return annotation (same rule as `declared_return`); nil
    # otherwise. Run on the def's own body inference, so its type params
    # (`T`) are meaningful and stay open.
    def narrowed_return(site : Semantics::Site, owner : Semantics::TypeId) : TyId?
      Infer.narrowed_return(@table, @ctx, return_type, site, owner)
    end

    def self.narrowed_return(table : TypeTable, ctx : DefContext, body_return : TyId,
                             site : Semantics::Site, owner : Semantics::TypeId) : TyId?
      item = site.item
      return nil unless item.kind.def?
      sig = item.signature || return nil
      return nil if sig.is_abstract
      text = sig.return_type || return nil
      declared = TypeExprParser.parse(text, table, ctx.ns, ctx.type_params)
      return nil if declared == table.void
      return nil unless narrowed_by_body?(table, declared)
      name = item.name
      key = sig.receiver ? "self.#{name}" : name
      return nil unless owner == Semantics::DefMap::PROGRAM || !overridden_below?(table.def_map, owner, key)
      return nil if table.unknown?(body_return) || body_return == table.no_return || bare_generic?(table, body_return)
      return nil unless subtypes?(table, body_return, declared) && !subtype?(table, declared, body_return)
      body_return
    end

    # Entry state of a reachable or analysed-unreachable block.
    def block_entry(b : Flow::BlockId) : Env?
      @in[b.value]?
    end

    # Was the block reached by the main (reachable-code) analysis?
    def reachable?(b : Flow::BlockId) : Bool
      @reached.includes?(b.value)
    end

    @reachable_count = 0
    @reached = Set(Int32).new

    def type_of(id : HIR::ExprId) : TyId
      @types[id]? || @table.unknown
    end

    # Join of every type assigned to *b* in this body.
    def binding_type(b : HIR::BindingId) : TyId
      @binding_types[b]? || @dead_binding_types[b]? || @table.unknown
    end

    # -- program points -----------------------------------------------------------

    # Environment right before *id* is evaluated (`ProgramPoint` Before),
    # by replaying its block from the block's entry state. Expressions
    # without an operation of their own (assignment targets) use the
    # operation of their parent: in `x = foo` the target sees the state
    # before the assignment.
    def env_before(id : HIR::ExprId) : Env?
      op_expr = id.as(HIR::ExprId?)
      while (x = op_expr) && !cfg.eval_block.has_key?(x)
        op_expr = @parent[x]?
      end
      target = op_expr || return nil
      blk = cfg[cfg.eval_block[target]]
      entry = @in[blk.id.value]? || return nil
      replay(blk, entry) { |op| op.kind.eval? && op.expr == target }
    end

    # Environment at a cursor *offset*: before the smallest expression
    # covering it. Between statements this is the state after the
    # preceding statement.
    def env_at(offset : UInt32) : Env?
      if e = @body.expr_at(offset)
        unless e.kind.seq? || e.kind.nop? || e.kind.missing?
          return env_before(e.id)
        end
      end
      # Whitespace: after the last operation that ends at or before offset.
      best = nil.as({Flow::Block, Int32}?)
      best_end = 0_u32
      cfg.blocks.each do |b|
        next unless @in.has_key?(b.id.value)
        b.ops.each_with_index do |op, i|
          r = @body.expr(op.expr).range
          next unless r.end <= offset && r.end >= best_end
          next if @body.expr(op.expr).kind.seq?
          best, best_end = {b, i}, r.end
        end
      end
      bb, idx = best || return nil
      entry = @in[bb.id.value]
      count = -1
      replay(bb, entry) { (count += 1) > idx }
    end

    # Type of *b* at *offset*, or nil when not known there.
    def binding_type_at(b : HIR::BindingId, offset : UInt32) : TyId?
      env_at(offset).try(&.[b]?)
    end

    @replaying = false

    private def replay(blk : Flow::Block, entry : Env, & : Flow::Op -> Bool) : Env
      saved_env = @env
      @replaying = true
      @env = entry.dup
      blk.ops.each do |op|
        break if yield op
        case op.kind
        in .enter?        then enter(op.expr)
        in .bind_default? then bind_default(op.expr)
        in .eval?         then eval_expr(op.expr)
        end
      end
      @env
    ensure
      @env = saved_env.not_nil!
      @replaying = false
    end

    # -- params ---------------------------------------------------------------

    private def seed_params : Nil
      @seeded_binding_types.clear
      @default_bind_set.clear
      omitted = @omitted_params
      index = -1
      @body.bindings.each do |b|
        next unless b.kind.param? || b.kind.block_param?
        index += 1
        given = @param_args[index]?
        given_known = given && !@table.unknown?(given)
        ty = if given_known
               given.not_nil!
             elsif r = b.restriction
               parse_type(r)
             else
               @table.unknown
             end
        # Splats: the call's tuple / named tuple when summarised for a
        # call; otherwise unknown sizes (`Tuple`, `NamedTuple`).
        if b.double_splat?
          ty = given_known ? given.not_nil! : (@table.named?("NamedTuple") || @table.unknown)
        elsif b.splat?
          ty = given_known ? given.not_nil! : (@table.named?("Tuple") || @table.unknown)
        elsif b.kind.block_param?
          ty = block_param_type(b.restriction, ty)
        elsif @summarising
          @default_bind_set << b.id if omitted && omitted.includes?(index)
        elsif b.restriction.nil? && !given_known
          @default_bind_set << b.id
        end
        @env[b.id] = ty
        unless @table.unknown?(ty)
          @binding_types[b.id] = ty
          @seeded_binding_types[b.id] = ty
        end
      end
    end

    # Applies an evaluated parameter default expression's type to its parameter
    # binding when eligible (standalone unrestricted defaults, or call-site
    # omitted defaults in summaries).
    private def bind_default(expr_id : HIR::ExprId) : Nil
      b = cfg.default_bindings[expr_id]? || return
      return unless @default_bind_set.includes?(b)
      dt = operand(expr_id)
      return if dt == @table.no_return || @table.unknown?(dt)
      # In standalone bodies, `def f(x = nil)` uses `nil` as an optional-param
      # sentinel rather than asserting `x` is exclusively `Nil`; binding `Nil`
      # alone would make `if x` branches infeasible.
      return if !@summarising && @table.nil_type?(dt)
      bd = @body.binding(b)
      if r = bd.restriction
        declared = @env[b]? || parse_type(r)
        ty = declared_flow(declared, dt)
        @env[b] = ty
        @binding_types[b] = ty unless @replaying && !@collecting
      else
        assign(b, dt)
      end
    end

    # `&block`: a `Proc(Nil)` (the block takes no args; its value is
    # dropped); `&block : T -> _` returns the caller's block value, which
    # summaries know (`yield_value`).
    private def block_param_type(restriction : String?, declared : TyId) : TyId
      unless restriction
        return @table.proc([] of TyId, nil_t)
      end
      pt = @table[declared]
      if pt.kind.proc? && @table.unknown?(pt.args.last) && restriction.rstrip.ends_with?('_')
        if (v = @yield_value) && !@table.unknown?(v)
          return @table.proc(pt.args[0...-1], v)
        end
      end
      declared
    end

    @source : String? = nil
    # Tree the body was lowered from, when the caller has it; the call CST
    # node a macro expansion needs is found in it by range.
    @tree : Syntax::Tree? = nil

    def with_source(text : String) : self
      @source = text
      self
    end

    # Source and tree together; enables macro-call expansion.
    def with_tree(tree : Syntax::Tree) : self
      @tree = tree
      with_source(tree.text)
    end

    # -- environment ------------------------------------------------------------

    private def assign(b : HIR::BindingId, ty : TyId) : Nil
      if @captured.includes?(b) && (all = @captured_types[b]?)
        # Captured (second pass): the join of every assignment in the body.
        ty = join(all, ty)
      end
      @env[b] = ty
      return if @replaying && !@collecting
      # Unreachable code (after a jump, an inactive `{% if %}` branch)
      # types a local only where it has no reachable assignment.
      live = @collecting ? @collecting_live : @main_pass
      types = live ? @binding_types : @dead_binding_types
      prev = types[b]?
      types[b] = prev ? join(prev, ty) : ty
    end

    private def join(a : TyId, b : TyId) : TyId
      return a if a == b
      u = @table.union(a, b)
      @table.member_count(u) > MAX_UNION ? @table.unknown : u
    end

    # Joins two incoming states. A binding missing on one side was not
    # assigned on that path yet: it may be Nil.
    private def join_env(a : Env, b : Env) : Env
      return a if a == b
      result = {} of HIR::BindingId => TyId
      a.each do |k, t|
        result[k] = (o = b[k]?) ? join(t, o) : join(t, nil_t)
      end
      b.each do |k, t|
        result[k] = join(t, nil_t) unless a.has_key?(k)
      end
      result
    end

    private def nil_t : TyId
      @table.nil_ty
    end

    # -- dataflow -----------------------------------------------------------------

    # Reverse postorder over normal and exception edges; unreachable blocks
    # follow in id order (roughly lexical).
    private def compute_order : Nil
      n = cfg.blocks.size
      @rank = Array(Int32).new(n, -1)
      post = [] of Int32
      seen = Array(Bool).new(n, false)
      # Iterative DFS: {block, next successor index}.
      stack = [{0, 0}]
      seen[0] = true
      while top = stack.last?
        b, i = top
        blk = cfg.blocks[b]
        succs = blk.succs
        total = succs.size + (blk.handler ? 1 : 0)
        if i < total
          stack[-1] = {b, i + 1}
          s = (i < succs.size ? succs[i] : blk.handler.not_nil!).value
          unless seen[s]
            seen[s] = true
            stack << {s, 0}
          end
        else
          post << b
          stack.pop
        end
      end
      @by_rank = post.reverse
      @reachable_count = @by_rank.size
      n.times { |b| @by_rank << b unless seen[b] }
      @by_rank.each_with_index { |b, r| @rank[b] = r }
      @pending = Array(Bool).new(n, false)
    end

    private def solve(entry : Env) : Nil
      compute_order
      @in[0] = entry
      @pending[0] = true
      # Hard cap on block transfers: oscillating values (block results that
      # feed back into their own parameters) must not hang the server.
      budget = cfg.blocks.size * (MAX_VISITS + 2) * 4
      while (r = @pending.index(true)) && (budget -= 1) >= 0
        Cooperative.checkpoint
        @pending[r] = false
        b = cfg.blocks[@by_rank[r]]
        alive = transfer(b, @in[b.id.value])
        propagate(b, alive)
      end
    end

    private def enqueue(b : Int32) : Nil
      @pending[@rank[b]] = true
    end

    # Runs a block's operations from *env*. Returns whether its end is
    # reachable.
    # Block holding each closure's `Enter`.
    @enter_block = {} of HIR::ExprId => Int32
    @reentries = Hash(Int32, Int32).new(0)

    private def transfer(b : Flow::Block, env : Env) : Bool
      @env = env.dup
      alive = true
      b.ops.each do |op|
        case op.kind
        in .enter?
          @enter_block[op.expr] = b.id.value
          enter(op.expr)
          next
        in .bind_default?
          bind_default(op.expr)
          next
        in .eval?
        end
        prev = @types[op.expr]?
        t = eval_expr(op.expr)
        if t == @table.no_return && alive
          k = @body.expr(op.expr).kind
          alive = false unless k.local_ref? || k.return? || k.break? || k.next?
        end
        notify_consumer(op.expr, b.id) if @main_pass && prev && prev != t
      end
      @end_env[b.id.value] = @env
      @live_out << b.id.value if alive && @main_pass
      alive
    end

    # A value read by an expression in another block changed (a closure's
    # value, a branch value of an `if`): reanalyse that block.
    private def notify_consumer(id : HIR::ExprId, from : Flow::BlockId) : Nil
      if blk = cfg.default_bind_block[id]?
        enqueue(blk.value) if blk != from && @in.has_key?(blk.value)
      end
      if @body.expr(id).kind.block? && (head = @enter_block[id]?)
        # The block's value feeds its own params (yield summaries keyed by
        # the block value): re-enter the closure, within the visit budget
        # (values can oscillate between iterations).
        @reentries[head] += 1
        enqueue(head) if @in.has_key?(head) && @reentries[head] <= MAX_VISITS
      end
      cur = @parent[id]?
      while c = cur
        if blk = cfg.eval_block[c]?
          enqueue(blk.value) if blk != from && @in.has_key?(blk.value)
          return
        end
        cur = @parent[c]?
      end
    end

    private def propagate(b : Flow::Block, alive : Bool) : Nil
      out_env = @end_env[b.id.value]
      if alive
        b.succs.each_with_index do |s, i|
          env = refine(out_env, b, i) || next
          merge_into(s.value, env)
        end
      end
      if h = b.handler
        # An exception may occur anywhere in the block.
        merge_into(h.value, join_env(@in[b.id.value], out_env))
      end
    end

    private def merge_into(s : Int32, env : Env) : Nil
      old = @in[s]?
      new = old ? join_env(old, env) : env
      return if old == new
      @visits[s] += 1
      if old && @visits[s] > MAX_VISITS
        new = new.to_h { |k, t| {k, old[k]? == t ? t : @table.unknown} }
        return if old == new
      end
      @in[s] = new
      enqueue(s)
    end

    # State along successor *i* of *b* (0 = true edge of a branch), or nil
    # when the edge is infeasible.
    private def refine(env : Env, b : Flow::Block, i : Int32) : Env?
      return env unless b.terminator == Flow::Terminator::Branch
      test = b.test || return env
      @env = env
      facts = edge_facts(test, i == 0)
      # Captured locals are not narrowed by truthiness (`if x`, if_var.md);
      # the compiler still narrows them by `is_a?`, `nil?` and `case`.
      if test.kind.truthy? && !@captured.empty?
        truthy_locals(test.cond).each { |k| facts.delete(k) if @captured.includes?(k) }
      end
      return env if facts.empty?
      refined = env.dup
      facts.each do |k, t|
        return nil if t == @table.no_return
        refined[k] = t
      end
      refined
    end

    private def edge_facts(test : Flow::Test, truthy : Bool) : Env
      case test.kind
      in .truthy?    then narrowing(test.cond, truthy)
      in .case_when? then case_facts(test.cond, test.subject.not_nil!, truthy)
      end
    end

    # `case x` / `when T`, `when nil`, `when .nil?`, `when .is_a?(T)`, and
    # `in T`: refines the subject local. Value conditions (`when 1`) only
    # narrow on a match, to the value's type.
    private def case_facts(cond : HIR::ExprId, subject : HIR::ExprId, truthy : Bool) : Env
      result = {} of HIR::BindingId => TyId
      s = @body.expr(subject)
      c = @body.expr(cond)
      # `case {a, b}` / `when {T, U}`: each element against its local. A
      # match fixes every element; a miss says nothing about any one.
      if s.kind.collection? && s.syntax.tuple_node? && c.kind.collection? && c.syntax.tuple_node?
        return result unless truthy && s.children.size == c.children.size
        s.children.zip(c.children) do |se, ce|
          case_facts(ce, se, true).each { |k, v| result[k] = v }
        end
        return result
      end
      # `case x = expr`: the assigned local.
      if s.kind.assign? && (tgt = s.children[0]?) && @body.expr(tgt).kind.local_ref?
        s = @body.expr(tgt)
      end
      return result unless s.kind.local_ref?
      b = s.binding || return result
      t = @env[b]? || return result
      target = case c.kind
               when .const?
                 ct = @table[operand(cond)]
                 ct.kind.metaclass? ? ct.args[0] : nil
               when .literal?
                 lt = operand(cond)
                 if c.syntax.nil_node?
                   lt
                 else
                   # `when 1`: a match means x == 1 (Int32); no fact otherwise.
                   result[b] = narrow_to(t, lt) if truthy && !@table.unknown?(lt) && !c.syntax.regex_node?
                   return result
                 end
               when .call?
                 if c.receiver.nil? && c.syntax.implicit_object_call?
                   case c.name
                   when "nil?"  then nil_t
                   when "is_a?" then c.type_text.try { |tt| parse_type(tt, c) }
                   end
                 elsif c.bare_call? && c.name == "_"
                   nil
                 end
               end
      return result if target.nil? || @table.unknown?(target)
      result[b] = truthy ? narrow_to(t, target) : exclude(t, target)
      result
    end

    # Blocks the main pass never reached (after jumps, behind infeasible
    # edges), in rank order: start from analysed predecessors, else from the
    # block they follow lexically, else from the rescued blocks, else empty.
    private def solve_dead : Nil
      @by_rank.each do |bi|
        next if @in.has_key?(bi)
        b = cfg.blocks[bi]
        env = nil.as(Env?)
        b.preds.each do |p|
          e = @end_env[p.value]? || next
          e = refine(e, cfg[p], cfg[p].succs.index!(b.id)) || e
          env = env ? join_env(env, e) : e
        end
        if env.nil? && (f = b.fallback)
          env = @end_env[f.value]?
        end
        if env.nil?
          b.exc_preds.each do |p|
            e = @end_env[p.value]? || next
            env = env ? join_env(env, e) : e
          end
        end
        env ||= {} of HIR::BindingId => TyId
        @in[bi] = env
        transfer(b, env)
      end
    end

    # Value of a join expression from its reachable sources.
    private def block_merge_type(id : HIR::ExprId) : TyId
      srcs = cfg.merges[id]? || return @table.unknown
      live = srcs.select { |s| @live_out.includes?(s.block.value) }
      live = srcs.select { |s| @end_env.has_key?(s.block.value) } if live.empty? && !@main_pass
      ts = live.compact_map { |s| source_type(s) }
      res = @table.union(ts)
      res == @table.no_return && ts.any? { |t| t == @table.pending } ? @table.unknown : res
    end

    private def merge_type(id : HIR::ExprId) : TyId
      srcs = cfg.merges[id]? || return @table.unknown
      live = srcs.select { |s| @live_out.includes?(s.block.value) }
      live = srcs.select { |s| @end_env.has_key?(s.block.value) } if live.empty? && !@main_pass
      ts = live.compact_map { |s| source_type(s) }
      @table.union(ts)
    end

    private def source_type(s : Flow::Source) : TyId?
      t = s.expr.try { |x| source_value(x) } || nil_t
      case s.filter
      in .none?   then t
      in .truthy? then @table.without_nil(t)
      in .falsy?
        return t if @table.unknown?(t)
        falsy = @table.members(t).select { |m| @table.nil_type?(m) || bool?(m) }
        falsy.empty? ? nil : @table.union(falsy)
      end
    end

    # Type computed by an earlier operation.
    private def operand(id : HIR::ExprId) : TyId
      @types[id]? || @table.unknown
    end

    # -- visitor ---------------------------------------------------------------

    # Transfer function of one `Eval` operation; operands were evaluated by
    # earlier operations.
    private def eval_expr(id : HIR::ExprId) : TyId
      e = @body.expr(id)
      @eval_at = e.range.start
      ty = case e.kind
           when .literal?      then literal(e)
           when .nop?          then @table.named!("Nil")
           when .local_ref?    then e.binding.try { |b| @env[b]? } || @table.unknown
           when .self?         then self_at(e)
           when .instance_var? then ivar_type(e.name.not_nil!, class_var: false)
           when .class_var?    then ivar_type(e.name.not_nil!, class_var: true)
           when .const?        then const_type(e)
           when .assign?       then visit_assign(e)
           when .multi_assign? then visit_multi_assign(e)
           when .op_assign?    then visit_op_assign(e)
           when .type_decl?    then visit_type_decl(e)
           when .call?         then visit_call(e)
           when .if?, .unless?, .macro_if?, .case?, .begin?, .and?, .or?
             merge_type(id)
           when .while?, .until? then merge_type(id)
           when .seq?            then e.children.last?.try { |c| operand(c) } || nil_t
           when .not?            then @table.named!("Bool")
           when .collection?     then collection(e)
           when .type_of?
             # `typeof(a, b)` as a value is the type: its metaclass.
             ts = e.children.map { |c| operand(c) }
             ts.empty? ? @table.unknown : @table.metaclass(union_or_unknown(ts))
           when .proc_literal? then eval_proc(e)
           when .block?
             # `&proc` passes a value; literal and `&.foo` blocks merge
             # their exits (preserving pass-through `Pending` yields as
             # unknown rather than `NoReturn`).
             e.syntax.block_argument? ? (e.children.first?.try { |c| operand(c) } || @table.unknown) : block_merge_type(id)
           when .splat?, .double_splat? then e.children.first?.try { |c| operand(c) } || @table.unknown
           when .return?, .break?, .next?
             @jump_values[id] = e.children.size > 1 ? @table.tuple(e.children.map { |c| operand(c) }) : nil_t
             @table.no_return
           when .yield?
             ts = yield_arg_types(e)
             ts = [] of TyId if @replaying
             if (r = e.receiver) && !@replaying
               rt = operand(r)
               @with_self = (ws = @with_self) ? join(ws, rt) : rt
             end
             if @main_pass && !@replaying
               ts.each_with_index do |t, i|
                 (@yield_types[i]? || (@yield_types << [] of TyId; @yield_types[i])) << t
               end
             end
             # Value of the caller's block, when the summary was asked for
             # one call site; otherwise NoReturn: the block's value is not
             # known yet and contributes nothing (`Pending` seed), so
             # `memo = yield memo, e` keeps memo's other assignments.
             @yield_value || (@summarising ? @table.pending : @table.unknown)
           when .other?
             case e.syntax
             when .uninitialized_var?
               e.type_text.try { |t| parse_type(t, e) } || @table.unknown
             when .pointerof?
               e.children.first?.try { |c| @table.named?("Pointer", [operand(c)]) } || @table.unknown
             when .sizeof?, .instance_sizeof?, .alignof?, .instance_alignof?, .offsetof?
               @table.named!("Int32")
             when .method_proc?
               method_proc_type(e)
             when .nilable_constant?
               e.type_text.try { |tt| t = parse_type(tt, e); @table.unknown?(t) ? nil : @table.metaclass(t) } || @table.unknown
             else
               @table.unknown
             end
           when .global? then special_var_type(e)
           else
             @table.unknown
           end
      @types[id] = ty
      ty
    end

    # `->recv.name(T, U)`: Proc(T, U, R) with R the return of the overload
    # those param types select.
    private def method_proc_type(e : HIR::Expr) : TyId
      name = e.name || return @table.unknown
      params = (e.type_text || "").split('\u0000', remove_empty: true).map { |t| parse_type(t) }
      return @table.unknown if params.any? { |p| @table.unknown?(p) }
      recv = e.receiver.try { |r| operand(r) } || implicit_self(e)
      groups = method_groups(recv, name)
      groups = [{@table.unknown, top_level_sites(name)}] if groups.empty? && e.receiver.nil?
      site = CallSite.new(params.map { |p| CallArg.new(p) }, [] of {String, CallArg}, false, false)
      ret = return_type_of(resolver.resolve(groups, site), nil)
      @table.proc(params, ret)
    end

    # `$~` / `$1` (the last regex match in this scope): `$~` and `$1` raise
    # when there is no match, the `?` forms are nilable. `$?` is the last
    # `Process::Status`. Other globals are not modelled.
    private def special_var_type(e : HIR::Expr) : TyId
      return @table.unknown unless e.syntax.special_variable?
      name = e.name || return @table.unknown
      t = case name.rchop('?')
          when "$~"        then @table.named?("Regex::MatchData")
          when "$?"        then @table.named?("Process::Status")
          when /\A\$\d+\z/ then @table.named?("String")
          end
      t ||= @table.unknown
      name.ends_with?('?') && !@table.unknown?(t) ? @table.nilable(t) : t
    end

    # Namespace lookup for code outside defs (`class Foo; self.x; end`),
    # set by the caller; nil inside defs.
    property type_body_self : Proc(UInt32, TyId?)? = nil
    # Namespace at an offset of a file body (`class Foo; X; end` looks up
    # `X` in Foo); nil inside defs, whose namespace is `@ctx.ns`.
    property type_body_ns : Proc(UInt32, Semantics::TypeId)? = nil
    # Offset of the expression being evaluated (for `type_body_ns`).
    @eval_at = 0_u32

    # Namespace for constant and type lookups at the current expression.
    private def lookup_ns : Semantics::TypeId
      @type_body_ns.try(&.call(@eval_at)) || @ctx.ns
    end

    private def self_at(e : HIR::Expr) : TyId
      self_type_at(e.range.start)
    end

    # `self` at *offset*: the enclosing type's metaclass inside a
    # file-level type body or `def self.x`, else the body's instance
    # self.
    def self_type_at(offset : UInt32) : TyId
      @type_body_self.try(&.call(offset)) || @ctx.self_type
    end

    # Implicit receiver: `self` at the call site, or the `with x yield`
    # receiver of the innermost enclosing block that has one.
    private def implicit_self(e : HIR::Expr) : TyId
      unless @block_self.empty?
        cur = @parent[e.id]?
        while c = cur
          if ws = @block_self[c]?
            return ws
          end
          cur = @parent[c]?
        end
      end
      self_at(e)
    end

    # The `with x yield` receiver for code at *offset*, if inside such a
    # block.
    # Receiver type of a receiverless call: the block argument for
    # `&.foo`, the case subject for `when .foo?`; nil for other calls.
    def implicit_receiver_type(call_id : HIR::ExprId) : TyId?
      implicit_receiver(@body.expr(call_id))
    end

    def with_self_at(offset : UInt32) : TyId?
      @block_self.select { |id, _| @body.expr(id).range.contains?(offset) }
        .min_by? { |id, _| @body.expr(id).range.size }.try(&.[1])
    end

    @with_yield = {} of {Int32, UInt32, UInt32, UInt32} => Bool

    private def with_yield_def?(site : Semantics::Site) : Bool
      r = site.item.range
      @with_yield[{site.file.value.to_i32, r.start, r.end, site.item.fact_key}] ||= begin
        node = @source_loader.try(&.call(site))
        node ? def_has_yield?(node, with_recv: true) : false
      end
    end

    # `with` receivers per block expression (from the callee's summary).
    @block_self = {} of HIR::ExprId => TyId

    # The `with x yield` receiver of *call*'s viable candidates.
    private def with_self_of(call : HIR::Expr) : TyId?
      return nil if summary_depth <= 0
      # Cheap textual pre-check: only defs whose source has `with ... yield`.
      res = @resolutions[call.id]? || resolve_call(call)
      cands = res.candidates.select { |c| with_yield_def?(c.match.site) }
      return nil if cands.empty?
      ts = cands.compact_map do |c|
        summary(c, nil, for_yields: true).with_self.try { |t| Subst.apply(@table, t, c.match.bindings) }
      end
      ts.empty? ? nil : union_or_unknown(ts)
    end

    private def literal(e : HIR::Expr) : TyId
      case e.syntax
      when .integer?                                                   then int_literal(e.text || "")
      when .float_node?                                                then (e.text || "").ends_with?("f32") ? @table.named!("Float32") : @table.named!("Float64")
      when .string_node?, .chained_string?, .command?, .heredoc_start? then @table.named!("String")
      when .char_node?                                                 then @table.named!("Char")
      when .symbol_node?                                               then @table.named!("Symbol")
      when .true_node?, .false_node?                                   then @table.named!("Bool")
      when .nil_node?                                                  then @table.named!("Nil")
      when .regex_node?                                                then @table.named!("Regex")
      when .pseudo_constant?
        case e.text
        when "__LINE__", "__END_LINE__" then @table.named!("Int32")
        when "__FILE__", "__DIR__"      then @table.named!("String")
        else                                 @table.unknown
        end
      else @table.unknown
      end
    end

    INT_SUFFIXES = %w(i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64)

    private def int_literal(text : String) : TyId
      INT_SUFFIXES.each do |suf|
        if text.ends_with?(suf) && !text.starts_with?("0x")
          name = suf.starts_with?('i') ? "Int#{suf[1..]}" : suf.starts_with?('u') ? "UInt#{suf[1..]}" : "Float#{suf[1..]}"
          return @table.named!(name)
        end
      end
      if text.starts_with?("0x") && (m = text.match(/_?([iu]\d+)\z/))
        suf = m[1]
        return @table.named!(suf.starts_with?('i') ? "Int#{suf[1..]}" : "UInt#{suf[1..]}")
      end
      @table.named!(Infer.unsuffixed_int_type(text))
    end

    # Type of a suffix-less integer literal: Int32 if the value fits, else
    # Int64, else UInt64 (literals.md, integers).
    def self.unsuffixed_int_type(text : String) : String
      t = text.delete('_')
      neg = t.starts_with?('-')
      t = t.lchop('-').lchop('+')
      base = case t[0, 2]
             when "0x" then 16
             when "0o" then 8
             when "0b" then 2
             else           10
             end
      digits = base == 10 ? t : t[2..]
      v = digits.to_u128?(base) || return "Int32"
      if neg
        return "Int32" if v <= 2_u128**31
        return "Int64" if v <= 2_u128**63
      else
        return "Int32" if v < 2_u128**31
        return "Int64" if v < 2_u128**63
      end
      "UInt64"
    end

    private def collection(e : HIR::Expr) : TyId
      elems = [] of TyId
      # `*x` elements: a tuple contributes its elements; in arrays (and
      # array-likes) any enumerable contributes its element type.
      tuple_splat_unknown = false
      e.children.each do |c|
        ce = @body.expr(c)
        return @table.unknown if ce.kind.missing?
        unless ce.kind.splat?
          elems << operand(c)
          next
        end
        st = operand(c)
        t = @table[st]
        if t.kind.tuple?
          elems.concat(t.args)
        elsif e.syntax.tuple_node?
          tuple_splat_unknown = true
        else
          elems << (enumerable_element(st) || @table.unknown)
        end
      end
      return @table.unknown if tuple_splat_unknown
      named = e.named_args.map { |(n, v)| {n, operand(v)} }
      case e.syntax
      when .array_node?
        elem = e.type_text.try { |t| parse_type(t, e) } || (elems.empty? ? @table.unknown : union_or_unknown(elems))
        @table.named!("Array", [elem])
      when .hash_node?
        if k = e.type_text
          @table.named!("Hash", [parse_type(k, e), e.type_text2.try { |v| parse_type(v, e) } || @table.unknown])
        else
          keys = elems.each_slice(2).map(&.first).to_a
          vals = elems.each_slice(2).compact_map(&.[1]?).to_a
          @table.named!("Hash", [union_or_unknown(keys), union_or_unknown(vals)])
        end
      when .tuple_node?
        @table.tuple(elems)
      when .named_tuple?
        @table.named_tuple(named.map(&.[0]), named.map(&.[1]))
      when .range_node?
        # `..2` / `1..`: the missing bound is Nil (lowering records which
        # bound a single child is).
        b, en = case elems.size
                when 2 then {elems[0], elems[1]}
                when 1 then e.type_text2 == "begin" ? {elems[0], nil_t} : {nil_t, elems[0]}
                else        {nil_t, nil_t}
                end
        @table.named!("Range", [b, en])
      when .array_like?, .hash_like?
        # `Set{1, 2}` → Set(Int32), `StringMap{"a" => 1}` → Hash(String, Int32),
        # `CustomMap{"a" => 1}` → CustomMap(String, Int32)
        name = e.type_text || return @table.unknown
        base = parse_type(name, e)
        return @table.unknown if @table.unknown?(base)
        bt = @table[base]
        return base unless bt.kind.named? && bt.args.empty?
        id = bt.def_id.not_nil!
        nparams = map[id].type_params.size
        args = if e.syntax.hash_like? && nparams == 2 && !elems.empty?
                 keys = elems.each_slice(2).map(&.first).to_a
                 vals = elems.each_slice(2).compact_map(&.[1]?).to_a
                 [union_or_unknown(keys), union_or_unknown(vals)]
               elsif nparams == 1 && !elems.empty?
                 [union_or_unknown(elems)]
               else
                 [] of TyId
               end
        @table.named(id, args)
      else
        @table.unknown
      end
    end

    # T of the `Enumerable(T)` (or `Iterator(T)`) ancestor of *t*.
    private def enumerable_element(t : TyId) : TyId?
      ty = @table[t]
      case ty.kind
      when .tuple?
        return union_or_unknown(ty.args)
      when .named?
        def_id = ty.def_id.not_nil!
        enum_id = map.lookup_path("::Enumerable") || return nil
        return nil unless map.ancestors(def_id).includes?(enum_id)
        bindings = generic_bindings_for(def_id, ty.args, enum_id)
        tparam = map[enum_id].type_params.first? || return nil
        # Bindings propagate through `include Enumerable(T)` refs.
        bindings[tparam]?
      end
    end

    # Instance type of a metaclass (`typeof(x)` value → type of x).
    private def instance_of(t : TyId) : TyId
      ty = @table[t]
      ty.kind.metaclass? ? ty.args[0] : @table.unknown
    end

    private def union_or_unknown(ts : Array(TyId)) : TyId
      return @table.unknown if ts.empty?
      u = @table.union(ts)
      @table.member_count(u) > MAX_UNION ? @table.unknown : u
    end

    private def const_type(e : HIR::Expr) : TyId
      text = e.name || return @table.unknown
      shadowed = !map.shadowing_constant_owner(text, lookup_ns).nil?
      # `alias IntP = Pointer(Int32)` keeps its args through the parser
      # (lookup_path alone drops them).
      if !shadowed && !text.includes?('(') && (raw = alias_at(text)) && map[raw].kind.alias?
        t = parse_type(text)
        return @table.metaclass(t) unless @table.unknown?(t)
      end
      if !shadowed && (id = map.lookup_path(text, lookup_ns))
        info = map[id]
        if info.kind.alias?
          # Alias to a non-path type (`alias Cb = Int32 -> Nil`).
          if (target = info.sites.first?.try(&.item.detail))
            return @table.metaclass(TypeExprParser.parse(target, @table, info.namespace || Semantics::DefMap::PROGRAM))
          end
        end
        return @table.metaclass(generic_self(id, e))
      end
      # Constant value: `FOO = 1`.
      owner_path, _, name = text.rpartition("::")
      owners = owner_path.empty? ? scope_chain : [map.lookup_path(owner_path, lookup_ns)].compact
      owners.each do |o|
        map.lookup_member(o, name).each do |site|
          next unless site.item.kind.constant?
          # Enum members are values of the enum, whatever their value text.
          if (eo = enum_owner(o, site))
            return @table.named(eo)
          end
          return const_value_type(site, o)
        end
        # `@[Flags]` enums get `None` and `All` from the compiler.
        if name.in?("None", "All") && map[o].kind.enum? && flags_enum?(o)
          return @table.named(o)
        end
      end
      # Defined by the compiler, with no source (`ARGC_UNSAFE`,
      # `Crystal::VERSION`).
      owners.each do |o|
        if entry = CompilerConstants.find(map[o].full_name, name)
          return TypeExprParser.parse(entry.type, @table, Semantics::DefMap::PROGRAM)
        end
      end
      # Inherited generic type parameter visible in a subtype's method body
      # (e.g. `class UserQuery; include Queryable(User); def f; T.new; end`).
      if !shadowed && !text.includes?("::")
        self_inst = self_for(@ctx.self_type)
        st = @table[self_inst]
        if st.kind.named? && (sid = st.def_id) && !map[sid].types.has_key?(text)
          if (bt = generic_bindings(sid, st.args)[text]?) && !@table.unknown?(bt)
            return @table.metaclass(bt)
          end
        end
      end
      @table.unknown
    end

    # Type of the constant declared at *site* in *owner* (hover): an enum
    # member is a value of its enum, else the value's type.
    def constant_type(site : Semantics::Site, owner : Semantics::TypeId) : TyId
      return @table.unknown unless site.item.kind.constant?
      enum_owner(owner, site).try { |eo| return @table.named(eo) }
      const_value_type(site, owner)
    end

    # Stateless entry point for hovering a constant without inferring a
    # surrounding body.
    def self.constant_type(
      map : Semantics::DefMap,
      table : TypeTable,
      site : Semantics::Site,
      owner : Semantics::TypeId,
      *,
      summaries : Summaries? = nil,
      source_loader : SourceLoader? = nil,
      macro_expander : MacroExpander? = nil,
      def_body_expander : DefBodyExpander? = nil,
    ) : TyId
      return table.unknown unless site.item.kind.constant?
      enum_owner(map, owner, site).try { |eo| return table.named(eo) }
      value = site.item.detail || return table.unknown
      t = value_text_type(value, table, owner, source_loader: source_loader)
      table.unknown?(t) ? const_expr_type(map, table, site, owner, summaries, source_loader, macro_expander, def_body_expander) : t
    end

    private def flags_enum?(id : Semantics::TypeId) : Bool
      map[id].sites.any? { |s| s.item.annotations.any? { |a| a == "Flags" || a == "::Flags" } }
    end

    # The type item *text* names, without following aliases.
    private def alias_at(text : String) : Semantics::TypeId?
      names = text.lchop("::").split("::")
      cur = text.starts_with?("::") ? Semantics::DefMap::PROGRAM : lookup_ns
      names.each_with_index do |n, i|
        cur = map.lookup_path_item(n, cur, lookup_self: i == 0, lookup_in_namespace: i == 0) || return nil
      end
      cur
    end

    # The enum that declares *site* when *site* is one of its members
    # (lookup may find it through an ancestor of *from*).
    private def enum_owner(from : Semantics::TypeId, site : Semantics::Site) : Semantics::TypeId?
      Infer.enum_owner(map, from, site)
    end

    protected def self.enum_owner(map : Semantics::DefMap, from : Semantics::TypeId, site : Semantics::Site) : Semantics::TypeId?
      map.ancestors(from).find do |a|
        map[a].kind.enum? && map[a].members[site.item.name]?.try(&.includes?(site))
      end
    end

    # `value` of an enum: its base type (`enum E : UInt8`), Int32 by default.
    private def enum_base(id : Semantics::TypeId) : TyId
      info = map[id]
      base = info.sites.compact_map(&.item.header.try(&.base_type)).first?
      base ? TypeExprParser.parse(base, @table, info.namespace || Semantics::DefMap::PROGRAM) : @table.named!("Int32")
    end

    # `Array(Int32)` as an expression: metaclass of the instantiated type.
    private def generic_self(id : Semantics::TypeId, e : HIR::Expr) : TyId
      text = e.name.not_nil!
      return @table.named(id) unless text.includes?('(')
      TypeExprParser.parse(text, @table, lookup_ns, @ctx.type_params, typeofs: typeof_map(e))
    end

    @const_cache = {} of {Int32, String} => TyId

    # Infers a constant's type from its value text by parsing it as a tiny
    # expression: literals and `T.new` only.
    private def const_value_type(site : Semantics::Site, owner : Semantics::TypeId) : TyId
      value = site.item.detail || return @table.unknown
      key = {owner.value, site.item.name}
      @const_cache[key] ||= begin
        t = Infer.value_text_type(value, @table, owner, source_loader: @source_loader)
        @table.unknown?(t) ? const_expr_type(site, owner) : t
      end
    end

    MAX_CONST_BYTES = 4096

    # Builds a synthetic assignment containing the first ~1 KB of a big
    # literal value, closed off after the last complete top-level entry:
    # `Slice(UInt64).literal(1, 2, 3, ...)` → `Slice(UInt64).literal(1, 2)`,
    # `{"a" => 1, ...}` → `{"a" => 1}`.
    private def self.truncated_value_src(text : String) : String?
      stripped = text.strip
      if stripped.starts_with?("begin") && stripped.ends_with?("end")
        # `begin; data = Array(T).new(n); put(...) x1000; data; end`: keep
        # the first statements and the final value.
        lines = stripped.lines
        body = lines[1, Math.min(4, lines.size - 2)] + lines[-2..-2]
        return "x = begin\n" + body.join('\n') + "\nend"
      end
      truncated = Syntax::Scan.truncate_collection_prefix(text) || return nil
      "x = " + truncated
    end

    # Infers a constant's value expression (`%w(a b)`, `[1, 2]`, calls) as
    # a tiny body in the owner's namespace, through the summary cache.
    private def const_expr_type(site : Semantics::Site, owner : Semantics::TypeId) : TyId
      Infer.const_expr_type(map, @table, site, owner, @summaries, @source_loader, @macro_expander, @def_body_expander)
    end

    protected def self.const_expr_type(
      map : Semantics::DefMap,
      table : TypeTable,
      site : Semantics::Site,
      owner : Semantics::TypeId,
      summaries : Summaries?,
      source_loader : SourceLoader?,
      macro_expander : MacroExpander?,
      def_body_expander : DefBodyExpander? = nil,
    ) : TyId
      cache = summaries || return table.unknown
      loader = source_loader || return table.unknown
      self_t = owner == Semantics::DefMap::PROGRAM ? table.unknown : table.metaclass(table.named(owner))
      # Big data tables (`POW10_SPLIT = [...]` with thousands of entries)
      # are typed from a prefix: their first elements decide the element
      # type in practice, and lowering them all costs hundreds of ms.
      cache.get(site, self_t, [] of TyId) do
        truncated_tree : Syntax::Tree? = nil
        begin
          rhs = if site.item.range.size > MAX_CONST_BYTES
                  # Data table: infer a truncated copy (first entries) rather
                  # than parsing thousands of elements.
                  src = truncated_value_src(site.item.detail || "") || next nil
                  truncated_tree = Syntax::Parser.parse(src)
                  truncated_tree.root.named_child(0).try(&.field(Syntax::Field::Rhs)) || next nil
                else
                  node = loader.call(site) || next nil
                  node.field(Syntax::Field::Rhs) || next nil
                end
          ctx = DefContext.new(owner, self_t, map[owner].type_params)
          inner = Infer.new(HIR::LowerBody.lower(rhs), ctx, table)
          inner.source_loader = loader
          inner.summaries = cache
          inner.summarising = true
          inner.macro_expander = macro_expander
          inner.def_body_expander = def_body_expander
          inner.file = site.file
          inner.with_tree(rhs.tree).run
          Summaries::Summary.new(inner.return_type, [] of TyId)
        ensure
          truncated_tree.try(&.dispose)
        end
      end.returns.tap { |t| return table.unknown if t == table.pending }
    end

    def self.value_text_type(value : String, table : TypeTable, ns : Semantics::TypeId,
                             type_params : Enumerable(String) = [] of String,
                             *, source_loader : SourceLoader? = nil) : TyId
      v = value.strip
      return table.unknown if v.empty?
      case v
      when /\A-?\d[\d_]*(_?[iu]\d+)?\z/       then return table.named!(v =~ /([iu]\d+)\z/ ? ($1.starts_with?('i') ? "Int#{$1[1..]}" : "UInt#{$1[1..]}") : unsuffixed_int_type(v))
      when /\A-?\d[\d_]*\.\d[\d_]*(_?f32)?\z/ then return table.named!(v.ends_with?("f32") ? "Float32" : "Float64")
      when /\A:[\w?!]+\z/                     then return table.named!("Symbol")
      when "true", "false"                    then return table.named!("Bool")
      when "nil"                              then return table.named!("Nil")
      end

      return table.named!("String") if single_double_quoted?(v) || single_percent_string?(v)
      return table.named!("Symbol") if single_quoted_symbol?(v)
      return table.named!("Char") if single_char_literal?(v)
      return table.named!("Regex") if single_regex_literal?(v)

      if v.starts_with?("[] of ")
        rest = v[6..]
        elem, pos = TypeExprParser.parse_prefix(rest, table, ns, type_params)
        return table.named!("Array", [elem]) if pos > 0 && rest[pos..].strip.empty?
        return table.unknown
      end
      if v.starts_with?("{} of ")
        rest = v[6..]
        key, pos = TypeExprParser.parse_prefix(rest, table, ns, type_params)
        return table.unknown if pos == 0
        after_key = rest[pos..].lstrip
        return table.unknown unless after_key.starts_with?("=>")
        val_rest = after_key[2..]
        val, vpos = TypeExprParser.parse_prefix(val_rest, table, ns, type_params)
        return table.named!("Hash", [key, val]) if vpos > 0 && val_rest[vpos..].strip.empty?
        return table.unknown
      end

      if call = parse_type_call(v, table, ns, type_params)
        t, method = call
        if method == "new"
          # A bare generic (`Array.new(n) { ... }`) takes its args from the
          # call, a custom `self.new` may return another type: both are
          # left to the full inference of the value.
          ty = table[t]
          bare = ty.kind.named? && ty.args.empty? && !table.def_map[ty.def_id.not_nil!].type_params.empty?
          return bare || custom_new?(table, t, v, source_loader: source_loader) ? table.unknown : t
        end
      end

      table.unknown
    end

    # Parses a standalone `Type.method(...)` call at the start of *v* using
    # `TypeExprParser.parse_prefix`, handling arbitrary nested generics and
    # rejecting chained calls or binary expressions after the call.
    private def self.parse_type_call(v : String, table : TypeTable, ns : Semantics::TypeId,
                                     type_params : Enumerable(String) = [] of String) : {TyId, String}?
      return nil unless v.starts_with?("::") || v[0]?.try(&.ascii_uppercase?)
      ty, pos = TypeExprParser.parse_prefix(v, table, ns, type_params, path_only: true)
      return nil if pos == 0 || table.unknown?(ty)
      i = pos
      while v[i]?.try(&.whitespace?)
        i += 1
      end
      return nil unless v[i]? == '.'
      name_start = i + 1
      first = v[name_start]?
      return nil unless first && (first.ascii_lowercase? || first == '_')
      j = name_start + 1
      while (c = v[j]?) && (c.ascii_alphanumeric? || c == '_')
        j += 1
      end
      j += 1 if v[j]?.try { |c| c == '?' || c == '!' }
      name = v[name_start...j]
      return nil if name == "class"
      return nil unless standalone_call_tail?(v[j..])
      {ty, name}
    end

    # Checks whether *tail* (immediately after `Type.method`) is the
    # argument/block tail of a single standalone call, rather than a chained
    # call (`.foo`, `[0]`) or binary/modifier expression (`== x`, `+ 1`).
    private def self.standalone_call_tail?(tail : String) : Bool
      return true if tail.empty?
      first = tail.byte_at(0)
      if first == '('.ord
        close = Syntax::Scan.matching_delimiter(tail, 0, '('.ord.to_u8, ')'.ord.to_u8) || return false
        after = tail.byte_slice(close + 1).lstrip
        return true if after.empty?
        return balanced_block_tail?(after)
      end
      return false unless first.chr.whitespace?
      after = tail.lstrip
      return true if after.empty?
      return true if balanced_block_tail?(after)
      b = after.byte_at(0)
      return false if b.in?('='.ord, '!'.ord, '<'.ord, '>'.ord, '+'.ord, '-'.ord, '*'.ord, '/'.ord,
                        '%'.ord, '&'.ord, '|'.ord, '^'.ord, '?'.ord, '.'.ord, '['.ord)
      return false if after.matches?(/\A(?:if|unless|rescue|and|or|as|as\?|is_a\?|responds_to\?)(?![\w?!])/)
      true
    end

    private def self.balanced_block_tail?(after : String) : Bool
      if after.byte_at(0) == '{'.ord
        close = Syntax::Scan.matching_delimiter(after, 0, '{'.ord.to_u8, '}'.ord.to_u8)
        return !!close && close == after.bytesize - 1
      end
      !!(after.matches?(/\Ado(?![\w?!])/) && after.matches?(/(?<![\w?!])end\z/))
    end

    private def self.single_double_quoted?(v : String) : Bool
      v.bytesize >= 2 && v.byte_at(0) == '"'.ord && Syntax::Scan.skip_double_quoted(v.to_slice, 0) == v.bytesize
    end

    private def self.single_quoted_symbol?(v : String) : Bool
      v.bytesize >= 3 && v.byte_at(0) == ':'.ord && v.byte_at(1) == '"'.ord && Syntax::Scan.skip_double_quoted(v.to_slice, 1) == v.bytesize
    end

    private def self.single_char_literal?(v : String) : Bool
      v.bytesize >= 3 && v.byte_at(0) == '\''.ord && Syntax::Scan.skip_char_literal(v.to_slice, 0) == v.bytesize
    end

    private def self.single_percent_string?(v : String) : Bool
      v.bytesize >= 3 && v.byte_at(0) == '%'.ord &&
        Syntax::Scan.skip_percent_literal(v.to_slice, 0, string_only: true) == v.bytesize
    end

    private def self.single_regex_literal?(v : String) : Bool
      n = v.bytesize
      return false unless n >= 3 && v.byte_at(0) == '/'.ord
      close = Syntax::Scan.skip_regex_literal(v.to_slice, 0) || return false
      j = close
      while j < n
        mb = v.byte_at(j)
        return false unless mb == 'i'.ord || mb == 'm'.ord || mb == 'x'.ord
        j += 1
      end
      true
    end

    # A `self.new` of *t* (or a superclass) that *text*'s call definitely
    # matches and that may not return a *t*: its return type is another
    # one, or its body doesn't end in `new(...)`. With argument types
    # unknown, other overloads may match (the `self.new(pull :
    # JSON::PullParser)` that `json/from_json.cr` adds to stdlib types):
    # not custom.
    private def self.custom_new?(table : TypeTable, t : TyId, text : String,
                                 *, source_loader : SourceLoader? = nil) : Bool
      cur = table[t].def_id
      map = table.def_map
      resolver = CallResolver.new(table)
      site = nil.as(CallSite?)
      while id = cur
        cur = map.superclass(id)
        (map[id].members["self.new"]? || next).each do |s|
          next unless s.item.kind.def?
          next if s.item.annotations.any?(&.includes?("Primitive"))
          site ||= value_call_site(table, text) || return false
          c = resolver.bind(MethodMatch.new(s, id, {} of String => TyId), t, site) || next
          next unless resolver.compat(c, site, c.arg_types).compatible?
          custom = if r = s.item.signature.try(&.return_type)
                     TypeExprParser.parse(r, table, id, map[id].type_params, t) != t
                   else
                     !class_method_news?(s, source_loader)
                   end
          return true if custom
        end
      end
      false
    end

    # Shape of the call that *text* is (`Foo.new(1, x: 2) { }`), with the
    # literal arguments typed (`value_text_type`), the others unknown; nil
    # when it doesn't parse as one call.
    private def self.value_call_site(table : TypeTable, text : String) : CallSite?
      return nil if text.size > 512
      Syntax::Parser.with_tree("__v = (#{text})") do |tree|
        rhs = tree.root.named_child(0).try(&.field(Syntax::Field::Rhs)) || return nil
        return nil if rhs.has_error?
        body = HIR::LowerBody.lower(rhs)
        call = body.expr(body.root)
        # `(...)` lowers to a one-statement Seq.
        while call.kind.seq? && call.children.size == 1
          call = body.expr(call.children[0])
        end
        return nil unless call.kind.call?
        arg = ->(e : HIR::Expr) do
          r = e.range
          e.kind.literal? ? CallArg.new(value_text_type(tree.text.byte_slice(r.start, r.end - r.start), table, Semantics::DefMap::PROGRAM), literal: e.syntax) : CallArg.new(table.unknown)
        end
        args = [] of CallArg
        dsplat = false
        call.children.each do |c|
          e = body.expr(c)
          case e.kind
          when .splat?        then args << CallArg.new(table.unknown, splat: true)
          when .double_splat? then dsplat = true
          else                     args << arg.call(e)
          end
        end
        named = call.named_args.map { |(n, v)| {n, arg.call(body.expr(v))} }
        CallSite.new(args, named, dsplat, !call.block.nil?)
      end
    end

    private def scope_chain : Array(Semantics::TypeId)
      chain = [] of Semantics::TypeId
      cur = lookup_ns.as(Semantics::TypeId?)
      while c = cur
        chain << c
        cur = map[c].namespace
      end
      chain
    end

    # -- ivars ------------------------------------------------------------------

    @ivar_cache = {} of String => TyId

    # Declared ivar type from the owner and its ancestors: `@x : T`,
    # accessor macros, `def initialize(@x : T)`.
    private def ivar_type(name : String, class_var : Bool) : TyId
      @ivar_cache[name] ||= begin
        t = lookup_ivar_type(owner_type_id, name, class_var)
        if !class_var && !@table.unknown?(t) && (owner = owner_type_id)
          st = @table[@ctx.self_type]
          st = @table[st.args[0]] if st.kind.metaclass?
          if st.kind.named? && (sid = st.def_id) && st.args.size == map[sid].type_params.size
            bindings = @table.generic_bindings_for(sid, st.args, owner)
            if bindings.any? { |_, v| !@table.unknown?(v) }
              concrete = bindings.reject { |_, v| @table.unknown?(v) }
              t = Subst.apply(@table, t, concrete) unless concrete.empty?
            end
          end
        end
        t
      end
    end

    private def lookup_ivar_type(owner : Semantics::TypeId?, name : String, class_var : Bool) : TyId
      Infer.ivar_type(map, @table, owner, name, class_var, @ctx,
        summaries: @summaries, source_loader: @source_loader,
        macro_expander: @macro_expander, def_body_expander: @def_body_expander)
    end

    private def owner_type_id : Semantics::TypeId?
      @ctx.ns == Semantics::DefMap::PROGRAM ? nil : @ctx.ns
    end

    def self.ivar_type(
      map : Semantics::DefMap,
      table : TypeTable,
      owner : Semantics::TypeId?,
      name : String,
      class_var : Bool,
      ctx : DefContext,
      *,
      summaries : Summaries? = nil,
      source_loader : SourceLoader? = nil,
      macro_expander : MacroExpander? = nil,
      def_body_expander : DefBodyExpander? = nil,
    ) : TyId
      return table.unknown unless owner
      kind = class_var ? Items::ItemKind::ClassVar : Items::ItemKind::InstanceVar
      map.ancestors(owner).each do |anc|
        info = map[anc]
        types = [] of TyId
        assigned = [] of Semantics::Site
        if sites = info.members[name]?
          # The compiler's type replaces a guess from an initializer's value.
          compiled = sites.any? { |s| s.item.kind == kind && s.item.origin.compiler? }
          sites.each do |site|
            next unless site.item.kind == kind
            next if compiled && site.item.initializer?
            if site.item.origin.assigned_or_param?
              assigned << site
              next
            end
            if d = site.item.detail
              t = if site.item.initializer?
                    v = value_text_type(d, table, anc, info.type_params, source_loader: source_loader)
                    table.unknown?(v) ? ivar_init_expr_type(site, d, map, table, anc, class_var, summaries, source_loader, macro_expander, def_body_expander: def_body_expander) : v
                  else
                    v = TypeExprParser.parse(d, table, anc, info.type_params)
                    table.unknown?(v) ? value_text_type(d, table, anc, info.type_params, source_loader: source_loader) : v
                  end
              types << t unless table.unknown?(t)
            end
          end
        end
        # `def initialize(@x : T)` params.
        unless class_var
          summaries.try &.note_call_name("initialize")
          info.members["initialize"]?.try &.each do |site|
            site.item.signature.try &.params.each do |p|
              next unless p.name == name && (r = p.restriction)
              t = TypeExprParser.parse(r, table, anc, info.type_params)
              types << t unless table.unknown?(t)
            end
          end
        end
        return table.union(types) unless types.empty?
        unless assigned.empty?
          return assigned_ivar_type(map, table, anc, name, class_var, assigned,
            summaries: summaries, source_loader: source_loader,
            macro_expander: macro_expander, def_body_expander: def_body_expander)
        end
      end
      table.unknown
    end

    # Infers a class-level or def-body `@x = expr` / `@@x = expr` or untyped
    # accessor / `record` default through `Summaries#ivar_init`, matching
    # `const_expr_type`. Class-body `@x = expr` and `property`/`getter`
    # defaults evaluate with metaclass `self`; built-in `record` defaults and
    # instance-def assignments evaluate with instance `self` (`def self.*`
    # assignments use metaclass `self`).
    private def self.ivar_init_expr_type(
      site : Semantics::Site,
      text : String,
      map : Semantics::DefMap,
      table : TypeTable,
      anc : Semantics::TypeId,
      class_var : Bool,
      summaries : Summaries?,
      source_loader : SourceLoader?,
      macro_expander : MacroExpander?,
      *,
      def_body_expander : DefBodyExpander? = nil,
      def_self : Bool = false,
      enclosing_sig : Items::Signature? = nil,
    ) : TyId
      return literal_expr_type(text, table, anc) unless summaries
      return table.unknown if text.bytesize > MAX_CONST_BYTES
      info = map[anc]
      inst_t = table.named(anc, info.type_params.map { |p| table.type_param(p) })
      self_t = if def_self
                 site.item.doc.try(&.starts_with?("self.")) ? table.metaclass(inst_t) : inst_t
               else
                 record_initializer?(site, info, class_var) ? inst_t : table.metaclass(inst_t)
               end
      summaries.ivar_init(site, self_t) do
        wrapped = if def_src = enclosing_def_init_source(site, text, enclosing_sig)
                    tparams = info.type_params + enclosing_sig.not_nil!.free_vars
                    Syntax::Parser.with_tree(def_src) do |tree|
                      next nil.as(Summaries::Summary?) if tree.has_error?
                      def_node = tree.root.named_children.first?
                      next nil.as(Summaries::Summary?) unless def_node && def_node.kind.method_def?
                      ctx = DefContext.new(anc, self_t, tparams)
                      inner = Infer.new(HIR::LowerBody.lower(def_node), ctx, table)
                      inner.source_loader = source_loader
                      inner.summaries = summaries
                      inner.summarising = false
                      inner.macro_expander = macro_expander
                      inner.def_body_expander = def_body_expander
                      inner.file = site.file
                      inner.with_tree(tree).run
                      Summaries::Summary.new(inner.return_type, [] of TyId).as(Summaries::Summary?)
                    end
                  end
        next wrapped if wrapped
        with_initializer_rhs(text) do |rhs, tree|
          ctx = DefContext.new(anc, self_t, info.type_params)
          inner = Infer.new(HIR::LowerBody.lower(rhs), ctx, table)
          inner.source_loader = source_loader
          inner.summaries = summaries
          inner.summarising = true
          inner.macro_expander = macro_expander
          inner.def_body_expander = def_body_expander
          inner.file = site.file
          inner.with_tree(tree).run
          Summaries::Summary.new(inner.return_type, [] of TyId)
        end
      end.returns.tap { |t| return table.unknown if t == table.pending }
    end

    private def self.enclosing_def_signature(map : Semantics::DefMap, owner : Semantics::TypeId, site : Semantics::Site) : Items::Signature?
      def_name = site.item.doc || return nil
      sites = map[owner].members[def_name]? || return nil
      def_site = sites.find { |s| s.item.kind.def? && s.file == site.file && s.item.range.covers?(site.item.range) }
      def_site.try(&.item.signature)
    end

    # When a def-body ivar assignment RHS references a parameter name of its
    # enclosing def, wraps it in a synthetic `def __ivar_init(...)` so
    # parameter restrictions, chained defaults, and method shadowing apply.
    private def self.enclosing_def_init_source(site : Semantics::Site, text : String, sig : Items::Signature?) : String?
      return nil unless sig && !sig.params.empty?
      is_param = site.item.origin.param?
      relevant = sig.params.select { |p| !is_param || p.range.start < site.item.range.start }
      return nil if relevant.empty?
      mentions = relevant.any? do |p|
        name = p.name.try(&.lchop("@@").lchop('@'))
        name && !name.empty? && text.includes?(name)
      end
      return nil unless mentions
      parts = [] of String
      relevant.each do |p|
        local = p.name.try(&.lchop("@@").lchop('@'))
        case p.kind
        in .splat?
          parts << (local && !local.empty? ? "*#{local}" : "*")
        in .double_splat?
          next unless local && !local.empty?
          parts << "**#{local}"
        in .block?
          next unless local && !local.empty?
          s = "&#{local}"
          s += " : #{p.restriction}" if p.restriction
          parts << s
        in .positional?
          next unless local && !local.empty?
          s = local
          s += " : #{p.restriction}" if p.restriction
          s += " = #{p.default}" if p.default
          parts << s
        end
      end
      return nil if parts.empty?
      "def __ivar_init(#{parts.join(", ")})\n#{text}\nend\n"
    end

    private def self.record_initializer?(site : Semantics::Site, info : Semantics::TypeInfo, class_var : Bool) : Bool
      return false if class_var
      return false unless builtin_macro_item?(site.item)
      info.sites.any? { |s| builtin_macro_item?(s.item) && s.item.kind.struct? }
    end

    private def self.builtin_macro_item?(item : Items::Item) : Bool
      item.builtin_macro_item?
    end

    private def self.with_initializer_rhs(text : String, &)
      {"__v = (#{text})", "__v = #{text}"}.each do |src|
        tree = Syntax::Parser.parse(src)
        rhs = tree.root.named_child(0).try(&.field(Syntax::Field::Rhs))
        if rhs && !rhs.has_error?
          begin
            return yield rhs, tree
          ensure
            tree.dispose
          end
        end
        tree.dispose
      end
      nil
    end

    # Type of an undeclared ivar from its `@x = v` assignments in defs
    # (type_inference.md rules 1-5): literals, `T.new`, class-method calls
    # with a declared return, restricted or defaulted params. Unknown if
    # any assignment can't be typed by these rules (the compiler would
    # reject the program). Nil joins in when some `initialize` of the type
    # doesn't assign it (or the type has none, for ivars only set later).
    def self.assigned_ivar_type(map : Semantics::DefMap, table : TypeTable, owner : Semantics::TypeId,
                                name : String, class_var : Bool, sites : Array(Semantics::Site),
                                *, summaries : Summaries? = nil, source_loader : SourceLoader? = nil,
                                macro_expander : MacroExpander? = nil,
                                def_body_expander : DefBodyExpander? = nil) : TyId
      info = map[owner]
      types = [] of TyId
      sites.each do |site|
        t = assigned_value_type(map, table, owner, site, class_var,
          summaries: summaries, source_loader: source_loader,
          macro_expander: macro_expander, def_body_expander: def_body_expander)
        return table.unknown if table.unknown?(t)
        types << t
      end
      unless class_var
        # Nil unless every `initialize` of the type assigns it unconditionally
        # (`@x ||= v` / `@x &&= v` read `@x` before writing, so `@x` stays nilable).
        summaries.try &.note_call_name("initialize")
        inits = (info.members["initialize"]? || [] of Semantics::Site).select(&.item.kind.def?)
        all_init = !inits.empty? && inits.all? do |i|
          sites.any? { |s| !s.item.origin.op_assigned? && s.file == i.file && i.item.range.covers?(s.item.range) }
        end

        types << table.nil_ty unless all_init
      else
        # Class vars are nil until assigned unless assigned at the type
        # level (those are declarations, handled above).
        types << table.nil_ty
      end
      table.union(types)
    end

    private def self.assigned_value_type(map : Semantics::DefMap, table : TypeTable, owner : Semantics::TypeId,
                                         site : Semantics::Site, class_var : Bool,
                                         *, summaries : Summaries? = nil, source_loader : SourceLoader? = nil,
                                         macro_expander : MacroExpander? = nil,
                                         def_body_expander : DefBodyExpander? = nil) : TyId
      text = site.item.detail || ""
      tparams = map[owner].type_params
      if text.starts_with?(": ")
        return TypeExprParser.parse(text[2..], table, owner, tparams)
      end
      v = (text.starts_with?("= ") ? text[2..] : text).strip
      return table.unknown if v.empty? || v == "?"
      t = value_text_type(v, table, owner, tparams, source_loader: source_loader)
      return t unless table.unknown?(t)
      if summaries
        enclosing_sig = enclosing_def_signature(map, owner, site)
        return ivar_init_expr_type(site, v, map, table, owner, class_var, summaries, source_loader, macro_expander,
          def_body_expander: def_body_expander, def_self: true, enclosing_sig: enclosing_sig)
      end
      t = literal_expr_type(v, table, owner)
      return t unless table.unknown?(t)
      # Fallback without summaries: `Type.method(...)` with a declared return
      # or `new` (skipping bare generics whose type args need full inference).
      if call = parse_type_call(v, table, owner, tparams)
        tt, method = call
        tr = table[tt]
        return table.unknown unless tr.kind.named?
        id = tr.def_id.not_nil!
        if method == "new"
          bare = tr.args.empty? && !map[id].type_params.empty?
          return table.unknown if bare || custom_new?(table, tt, v, source_loader: source_loader)
          return tt
        end
        class_sites = map.lookup_class_member(id, method)
        class_sites.each do |(csite, site_owner)|
          next unless csite.item.kind.def?
          r = csite.item.signature.try(&.return_type) || next
          ret = TypeExprParser.parse(r, table, site_owner, map[site_owner].type_params, tt)
          if site_owner == id && !tr.args.empty? && tr.args.size == map[id].type_params.size
            ret = Subst.apply(table, ret, map[id].type_params.zip(tr.args).to_h)
          end
          return ret
        end
        # Constructor-like class method without a return type whose body
        # ends in `new(...)` (the book's rule 4 body case).
        class_sites.each do |(csite, _)|
          return tt if csite.item.kind.def? && class_method_news?(csite, source_loader)
        end
      end
      table.unknown
    end

    # Literal values (`[1]`, `{1, "a"}`, `cond ? 1.5 : nil`, `1..2`) typed
    # by inferring the text as a small body without calls into other
    # code: only literals, collections, and `?:`/`||` joins of them.
    # Rule 1 of type_inference.md (and its literal-only spirit).
    def self.literal_expr_type(text : String, table : TypeTable, owner : Semantics::TypeId) : TyId
      return table.unknown if text.size > 512
      Syntax::Parser.with_tree("__v = (#{text})") do |tree|
        rhs = tree.root.named_child(0).try(&.field(Syntax::Field::Rhs)) || return table.unknown
        return table.unknown if rhs.has_error?
        body = HIR::LowerBody.lower(rhs)
        return table.unknown unless literal_value?(body, body.root)
        ctx = DefContext.new(owner, table.unknown, [] of String)
        inf = Infer.new(body, ctx, table).run
        t = inf.type_of(body.root)
        table.unknown?(t) ? table.unknown : t
      end
    end

    # Literal forms: literals, collections of them, boolean/comparison ops
    # on them, and `?:`/`if` branch values (the condition can be anything).
    private def self.literal_value?(body : HIR::Body, id : HIR::ExprId) : Bool
      e = body.expr(id)
      case e.kind
      when .literal?, .nop?, .not? then true
      when .and?, .or?             then e.children.all? { |c| literal_value?(body, c) }
      when .collection?            then e.children.all? { |c| literal_value?(body, c) } && e.named_args.all? { |(_, v)| literal_value?(body, v) }
      when .if?, .unless?          then e.children.size == 3 && literal_value?(body, e.children[1]) && literal_value?(body, e.children[2])
      when .seq?                   then e.children.last?.try { |c| literal_value?(body, c) } || false
      when .call?
        name = e.name || return false
        return true if name.in?("is_a?", "nil?", "responds_to?")
        return false unless e.block.nil? && e.named_args.empty?
        COMPARISONS.includes?(name) && e.children.size == 1 &&
          (e.receiver.try { |r| literal_value?(body, r) } || false) &&
          literal_value?(body, e.children[0])
      else false
      end
    end

    # Constructor-like class methods (`def self.build; new; end`) are recognised
    # from the def's CST loaded via *source_loader* (no global callback).
    private def self.class_method_news?(site : Semantics::Site, source_loader : SourceLoader?) : Bool
      node = source_loader.try(&.call(site)) || return false
      body = node.field(Syntax::Field::Body) || return false
      last = body.named_children.last? || return false
      (last.kind.call? && last.field(Syntax::Field::Receiver).nil? && last.field_text(Syntax::Field::Method) == "new") ||
        (last.kind.identifier? && last.text == "new")
    end

    # -- assignment ---------------------------------------------------------------

    private def visit_assign(e : HIR::Expr) : TyId
      target, value = e.children[0]?, e.children[1]?
      ty = value ? operand(value) : @table.unknown
      write_target(target, ty) if target
      ty
    end

    private def visit_multi_assign(e : HIR::Expr) : TyId
      n = e.target_count
      targets = e.children[0, n]
      val_count = e.children.size - n
      values = val_count > 0 ? Array(TyId).new(val_count) { |i| operand(e.children[n + i]) } : EMPTY_ARGS
      splat = targets.index { |t| @body.expr(t).kind.splat? }
      # `a, b = tuple`: the tuple's elements; `a, b = xs`: the element type.
      elems = values
      many = values.size == 1 && targets.size > 1
      if many
        t = @table[values[0]]
        elems = if t.kind.tuple?
                  t.args
                elsif t.kind.union? && !t.args.empty? && t.args.all? { |m| @table[m].kind.tuple? && @table[m].args.size == @table[t.args[0]].args.size }
                  # A union of same-size tuples: per-position unions.
                  n = @table[t.args[0]].args.size
                  (0...n).map { |i| union_or_unknown(t.args.map { |m| @table[m].args[i] }) }
                end
      end
      targets.each_with_index do |tgt, i|
        ty = if es = elems
               if splat.nil?
                 es[i]? || @table.unknown
               elsif i < splat
                 es[i]? || @table.unknown
               elsif i == splat
                 # `*rest` takes what the targets around it leave: a tuple.
                 tail = targets.size - splat - 1
                 count = es.size - splat - tail
                 count >= 0 ? @table.tuple(es[splat, count]) : @table.unknown
               else
                 es[es.size - (targets.size - i)]? || @table.unknown
               end
             else
               # Not a tuple: each target is an element; `*rest` an array.
               el = element_type(values[0])
               i == splat ? (@table.named?("Array", [el]) || @table.unknown) : el
             end
        write_target(tgt, ty)
      end
      @table.tuple(values)
    end

    private def visit_op_assign(e : HIR::Expr) : TyId
      target, value = e.children[0], e.children[1]
      vt = operand(value)
      tgt = @body.expr(target)
      # Locals from the environment; `@x ||= v` from the evaluated target.
      current = tgt.kind.local_ref? ? (tgt.binding.try { |b| @env[b]? } || @table.unknown) : operand(target)
      ty = case e.name
           when "||=" then @table.unknown?(current) ? vt : join(@table.without_nil(current), vt)
           when "&&=" then join(current, vt)
           else
             # `x += 1` → return type of `x.+(1)`.
             op = e.name.try(&.rchop('=')) || "+"
             call_return(current, op, [vt], nil) || primitive_op(current, op, [vt]) || current
           end
      write_target(target, ty)
      ty
    end

    private def visit_type_decl(e : HIR::Expr) : TyId
      value = e.children[0]?.try { |c| operand(c) }
      b = e.binding
      declared = b.try { |bid| declared_local(bid) }
      # Decision 3: the value's type within the declaration (`x : Int32? =
      # nil` is Nil here); without a value, the declared type.
      ty = if declared && value
             declared_flow(declared, value)
           else
             declared || value || @table.unknown
           end
      b.try { |bid| assign(bid, ty) }
      ty
    end

    @declared_local_cache = {} of HIR::BindingId => TyId?

    # Declared type of a `x : T` local, if any.
    private def declared_local(b : HIR::BindingId) : TyId?
      bd = @body.binding(b)
      return nil unless bd.kind.type_decl?
      r = bd.restriction || return nil
      if r.includes?("typeof(")
        # Its `type_declaration` expr carries the `typeof`s of the type text,
        # which may converge across worklist iterations.
        t = parse_type(r, @body.type_decl_expr(b))
        return @table.unknown?(t) ? nil : t
      end
      @declared_local_cache.fetch(b) do
        t = parse_type(r)
        @declared_local_cache[b] = @table.unknown?(t) ? nil : t
      end
    end

    # Assigning *value* to a local declared *declared*: the value's members
    # that fit (autocast literals take the declared type); the declared
    # type when nothing fits or the value is unknown.
    private def declared_flow(declared : TyId, value : TyId) : TyId
      return declared if @table.unknown?(value)
      kept = @table.members(value).select { |m| subtype?(m, declared) }
      kept.size == @table.members(value).size ? @table.union(kept) : declared
    end

    private def write_target(target : HIR::ExprId, ty : TyId) : Nil
      t = @body.expr(target)
      if t.kind.splat? && (inner = t.children[0]?)
        @types[target] = ty
        return write_target(inner, ty)
      end
      @types[target] = ty
      if (b = t.binding) && t.kind.local_ref?
        # A local declared `x : T` stays within T on later assignments.
        if declared = declared_local(b)
          ty = declared_flow(declared, ty)
        end
        assign(b, ty)
      end
    end

    # -- narrowing ----------------------------------------------------------------

    # Narrowing facts for a condition on simple locals: `x` (truthy → not
    # nil, falsy → its Nil/Bool part), `x.nil?`, `x.is_a?(T)`, `!cond`,
    # `a && b`, `a || b`, `x = v`. Reads `@env` (the state at the end of the
    # condition's block).
    private def narrowing(cond : HIR::ExprId, truthy : Bool) : Hash(HIR::BindingId, TyId)
      e = @body.expr(cond)
      result = {} of HIR::BindingId => TyId
      case e.kind
      when .local_ref?
        if (b = e.binding) && (t = @env[b]?) && !@table.unknown?(t)
          if truthy
            result[b] = @table.without_nil(t)
          else
            falsy = @table.members(t).select { |m| @table.nil_type?(m) || bool?(m) }
            result[b] = @table.union(falsy) unless falsy.empty?
          end
        end
      when .not?
        e.children[0]?.try { |c| result.merge!(narrowing(c, !truthy)) }
      when .and?
        if truthy
          e.children.each { |c| result.merge!(narrowing(c, true)) }
        end
      when .or?
        unless truthy
          e.children.each { |c| result.merge!(narrowing(c, false)) }
        end
      when .seq?
        e.children.last?.try { |c| result.merge!(narrowing(c, truthy)) }
      when .assign?
        # `if x = foo`: x is truthy in the then-branch.
        if truthy && (tgt = e.children[0]?) && (b = @body.expr(tgt).binding) && (t = @env[b]?) && !@table.unknown?(t)
          result[b] = @table.without_nil(t)
        end
      when .call?
        recv = e.receiver.try { |r| @body.expr(r) }
        b = recv.try(&.binding)
        if recv && recv.kind.local_ref? && b && (t = @env[b]?)
          case e.name
          when "nil?"
            result[b] = truthy ? @table.named!("Nil") : @table.without_nil(t)
          when "is_a?"
            if tt = e.type_text
              target = parse_type(tt, e)
              result[b] = truthy ? narrow_to(t, target) : exclude(t, target) unless @table.unknown?(target)
            end
          when "responds_to?"
            # `x.responds_to?(:m)`: the members that have a method `m`.
            if (arg = e.children[0]?) && (sym = symbol_text(arg))
              (r = responds_narrowing(t, sym, truthy)) && (result[b] = r)
            end
          end
        end
      end
      result
    end

    # Locals that *cond* tests by truthiness (`x`, `x = v`, through `!`,
    # `&&`, `||`).
    private def truthy_locals(cond : HIR::ExprId) : Array(HIR::BindingId)
      e = @body.expr(cond)
      case e.kind
      when .local_ref? then e.binding.try { |b| [b] } || [] of HIR::BindingId
      when .assign?    then e.children[0]?.try { |t| @body.expr(t).binding }.try { |b| [b] } || [] of HIR::BindingId
      when .not?, .and?, .or?, .seq?
        e.children.flat_map { |c| truthy_locals(c) }
      else [] of HIR::BindingId
      end
    end

    # `:foo` / `:"foo="` as cooked during HIR lowering.
    private def symbol_text(id : HIR::ExprId) : String?
      e = @body.expr(id)
      return nil unless e.kind.literal? && e.syntax.symbol_node?
      e.text
    end

    # Members of *t* that respond (truthy) / don't respond to *name*; nil
    # when unknown members make the split unsure.
    private def responds_narrowing(t : TyId, name : String, truthy : Bool) : TyId?
      return nil if @table.unknown?(t)
      yes = [] of TyId
      no = [] of TyId
      @table.members(t).each do |m|
        groups = method_groups(m, name)
        has = groups.any? { |(_, ms)| !ms.empty? } || !primitive_op(m, name, [] of TyId).nil?
        (has ? yes : no) << m
      end
      kept = truthy ? yes : no
      kept.empty? ? nil : @table.union(kept)
    end

    private def narrow_to(current : TyId, target : TyId) : TyId
      return target if @table.unknown?(current)
      kept = @table.members(current).select { |m| subtype?(m, target) }
      kept.empty? ? target : @table.union(kept)
    end

    private def exclude(current : TyId, target : TyId) : TyId
      return current if @table.unknown?(current)
      rest = @table.members(current).reject { |m| subtype?(m, target) }
      rest.empty? ? current : @table.union(rest)
    end

    # Nominal subtyping via DefMap ancestors (generic args ignored).
    def subtype?(a : TyId, b : TyId) : Bool
      Infer.subtype?(@table, a, b)
    end

    def self.subtype?(table : TypeTable, a : TyId, b : TyId) : Bool
      return true if a == b
      ta, tb = table[a], table[b]
      return table.members(b).any? { |m| subtype?(table, a, m) } if tb.kind.union?
      return false unless ta.kind.named? && tb.kind.named?
      return ta.args.empty? || tb.args.empty? || ta.args == tb.args if ta.def_id == tb.def_id
      table.def_map.ancestors(ta.def_id.not_nil!).includes?(tb.def_id.not_nil!)
    end

    # Whether every member of *a* fits *b* (a union body against a wider
    # annotation: `def f : Number; rand < 0.5 ? 1 : 1.0; end`).
    private def subtypes?(a : TyId, b : TyId) : Bool
      Infer.subtypes?(@table, a, b)
    end

    protected def self.subtypes?(table : TypeTable, a : TyId, b : TyId) : Bool
      table.members(a).all? { |m| subtype?(table, m, b) }
    end

    # Whether a member of *t* names a generic type without its arguments
    # (a bare `Hash` for `Hash(K, V)`, from `@raw.as?(Hash)`). `subtype?`
    # ignores generic args, so such a type would wrongly pass the return
    # narrowing check.
    private def bare_generic?(t : TyId) : Bool
      Infer.bare_generic?(@table, t)
    end

    protected def self.bare_generic?(table : TypeTable, t : TyId) : Bool
      map = table.def_map
      table.members(t).any? do |m|
        ty = table[m]
        ty.kind.named? && ty.args.empty? && (id = ty.def_id) && !map[id].type_params.empty?
      end
    end

    private def bool?(t : TyId) : Bool
      ty = @table[t]
      ty.kind.named? && map[ty.def_id.not_nil!].full_name == "Bool"
    end

    private def eval_proc(e : HIR::Expr) : TyId
      blk = e.children[0]?.try { |c| @body.expr(c) } || return @table.unknown
      # A declared return (`-> : Int32 | String { 1 }`) is the proc's type.
      ret = e.type_text.try { |t| parse_type(t) } || @types[blk.id]? || @table.unknown
      params = block_args(blk).map { |b| @body.binding(b).restriction.try { |r| parse_type(r) } || @table.unknown }
      @table.proc(params, ret)
    end

    # Entering a closure body (block params) or a rescue clause.
    private def enter(id : HIR::ExprId) : Nil
      e = @body.expr(id)
      if e.kind.rescue?
        e.binding.try { |b| assign(b, e.type_text.try { |t| parse_type(t) } || @table.named!("Exception")) }
        return
      end
      own = own_scope?(e)
      if own
        # Locals first assigned inside the block are fresh per iteration.
        @env.reject! { |k, _| k_in_scope?(k, e.scope) }
      end
      owner = cfg.closure_owner[id]?.try { |o| @body.expr(o) }
      args = block_args(e)
      param_types = owner && owner.kind.call? ? closure_param_types(owner, args.size) : [] of TyId
      if owner && owner.kind.call? && (ws = with_self_of(owner))
        @block_self[id] = ws
      end
      if e.syntax.implicit_object_call?
        @implicit_args[id] = param_types[0]? || @table.unknown
      end
      splat_at = args.index { |b| @body.binding(b).splat? }
      args.each_with_index do |b, i|
        binding = @body.binding(b)
        r = binding.restriction
        assign(b, if r
          parse_type(r)
        elsif binding.splat?
          # `|*args|` collects the arguments up to the bindings after it
          # (`|*a, b|`: `a` stops before `b`, which takes the last one).
          stop = param_types.size - (args.size - i - 1)
          @table.tuple(stop > i ? param_types[i...stop] : [] of TyId)
        elsif splat_at && splat_at < i
          # A binding after the splat counts from the end.
          idx = param_types.size - (args.size - i)
          idx >= i ? param_types[idx]? || @table.unknown : @table.unknown
        else
          param_types[i]? || @table.unknown
        end)
      end
    end

    private def k_in_scope?(b : HIR::BindingId, scope : HIR::ScopeId) : Bool
      sid = @body.binding(b).scope.as(HIR::ScopeId?)
      while s = sid
        return true if s == scope
        sid = @body.scope(s).parent
      end
      false
    end

    # Blocks from `do |x| ... end` / `{ ... }` / proc literals open a scope
    # covering exactly the block; `&.foo` / `&block` arguments do not.
    private def own_scope?(blk : HIR::Expr) : Bool
      blk.scope.value != 0 && @body.scope(blk.scope).range == blk.range && @body.scope(blk.scope).kind.block?
    end

    # Types of the values one `yield` yields, `*xs` expanded over the
    # positions (one unknown position when the tuple is unknown).
    private def yield_arg_types(e : HIR::Expr) : Array(TyId)
      ts = [] of TyId
      e.children.each do |c|
        x = @body.expr(c)
        if x.kind.splat?
          st = x.children[0]?.try { |v| operand(v) }
          if st && @table[st].kind.tuple?
            ts.concat(@table[st].args)
          else
            ts << (st || @table.unknown)
          end
        else
          ts << operand(c)
        end
      end
      ts
    end

    # Value a call's block produces: its body's value, or for `&proc` /
    # `&->foo` the proc's return type.
    private def block_value(b : HIR::ExprId) : TyId?
      t = @types[b]? || return nil
      return t unless @body.expr(b).syntax.block_argument?
      pt = @table[t]
      pt.kind.proc? ? pt.args.last : @table.unknown
    end

    # Block arg types for a call's block.
    private def closure_param_types(call : HIR::Expr, arity : Int32) : Array(TyId)
      name = call.name || return [] of TyId
      recv_t = call.receiver.try { |r| operand(r) }
      return [] of TyId if name.in?("as", "as?")
      return [@table.without_nil(recv_t)] if name == "try" && recv_t
      # The block's value from the previous closure iteration feeds yield
      # summaries whose arguments depend on it (`reduce(memo) { |acc, x| }`).
      block_ret = call.block.try { |b| block_value(b) }
      res = resolve_call(call)
      # A union receiver dispatches to every member at runtime, so each
      # block arg is the join over the targets, unpacked per target so
      # `|k, v|` over `{K, A} | {K, B}` still splits.
      if res.kind.multiple_runtime_targets?
        rows = res.candidates.map { |c| unpack(block_types_for([c], block_ret), arity) }
        return join_block_rows(rows)
      end
      # An abstract def without a block restriction gives the block args
      # of its concrete implementations.
      if res.candidates.size == 1 && abstract_without_block_restriction?(res.candidates[0]) &&
         (rows = descendant_block_rows(res.candidates[0], block_ret, arity))
        return join_block_rows(rows)
      end
      unpack(block_types_for(res.candidates, block_ret), arity)
    end

    # Per-position join of the block arg rows of several dispatch targets:
    # empty when any target gives no types.
    private def join_block_rows(rows : Array(Array(TyId))) : Array(TyId)
      return [] of TyId if rows.any?(&.empty?)
      n = rows.map(&.size).max? || 0
      (0...n).map { |i| union_or_unknown(rows.map { |r| r[i]? || @table.unknown }) }
    end

    # The candidate is an abstract def that says nothing about the block's
    # arguments (`abstract def each(&)` or no block parameter).
    private def abstract_without_block_restriction?(c : CallCandidate) : Bool
      sig = c.match.site.item.signature || return false
      return false unless sig.is_abstract
      bp = sig.params.find(&.kind.block?)
      bp.nil? || bp.restriction.nil?
    end

    # One row per concrete descendant's implementation, bound like
    # `virtual_return`; nil over MAX_VIRTUAL of them.
    private def descendant_block_rows(c : CallCandidate, block_ret : TyId?, arity : Int32) : Array(Array(TyId))?
      recv = @table[c.self_type]
      return nil unless recv.kind.named?
      name = c.match.site.item.name
      rows = [] of Array(TyId)
      map.descendants(recv.def_id.not_nil!).each do |d|
        next if map.abstract?(d)
        site = map.lookup_member(d, name).find { |s| s.item.kind.def? && !s.item.signature.try(&.is_abstract) } || next
        info = map[d]
        sub = @table.named(d, info.type_params.map { |p| @table.type_param(p) })
        cand = resolver.bind(MethodMatch.new(site, d, generic_bindings(d, [] of TyId)), sub,
          CallSite.new(c.arg_types[0, c.arg_params.size].map { |t| CallArg.new(t) }, [] of {String, CallArg}, false, !block_ret.nil?)) || next
        rows << unpack(block_types_for([cand], block_ret), arity)
        return nil if rows.size > MAX_VIRTUAL
      end
      rows
    end

    # One tuple yielded to `|k, v|` unpacks into the block's bindings.
    private def unpack(ts : Array(TyId), arity : Int32) : Array(TyId)
      ts.size == 1 && arity > 1 && @table[ts[0]].kind.tuple? ? @table[ts[0]].args : ts
    end

    # -- calls --------------------------------------------------------------------

    private def visit_call(e : HIR::Expr) : TyId
      t = visit_call_value(e)
      # `break v` in the call's block: v is also a possible value.
      if cfg.merges.has_key?(e.id)
        b = merge_type(e.id)
        return join(t, b) unless b == @table.no_return
      end
      t
    end

    private def visit_call_value(e : HIR::Expr) : TyId
      recv_t = e.receiver.try { |r| operand(r) }
      args = e.children.map { |c| operand(c) }
      block_ret = e.block.try { |b| block_value(b) }
      name = e.name || return block_ret || @table.unknown

      # Built-in pseudo-methods.
      case name
      when "as"
        return e.type_text.try { |t| parse_type(t, e) } || @table.unknown
      when "as?"
        return e.type_text.try { |t| @table.nilable(parse_type(t, e)) } || @table.unknown
      when "is_a?", "nil?", "responds_to?", "==", "!=", "===", "<", ">", "<=", ">=", "!"
        if name.in?("is_a?", "nil?", "responds_to?")
          return @table.named!("Bool")
        end
      when "not_nil!"
        return recv_t ? @table.without_nil(recv_t) : @table.unknown
      when "typeof", "sizeof", "instance_sizeof", "pointerof"
        return name == "pointerof" ? (args[0]?.try { |a| @table.named?("Pointer", [a]) } || @table.unknown) : (name == "typeof" ? @table.unknown : @table.named!("Int32"))
      end

      # `Enumerable.element_type(x)` / `Iterator.element_type(x)`: what x
      # yields from `each` (generic arg of Enumerable/Iterator ancestors).
      if name == "element_type" && args.size == 1 && recv_t && @table[recv_t].kind.metaclass?
        if (et = enumerable_element(args[0])) && !@table.unknown?(et)
          return et
        end
      end

      if name == "try" && recv_t && e.block
        # `x.try { |v| ... }`: v is x without Nil. The block runs for the
        # non-nil members (`Object#try`), `Nil#try` returns nil. With an
        # unknown receiver the result is still the block's value or nil.
        inner = block_ret || @table.unknown
        if @table.unknown?(recv_t)
          return @table.unknown?(inner) ? inner : @table.nilable(inner)
        end
        members = @table.members(recv_t)
        has_nil = members.any? { |m| @table.nil_type?(m) }
        return nil_t if members.all? { |m| @table.nil_type?(m) }
        return inner if @table.unknown?(inner) || !has_nil
        return @table.nilable(inner)
      end

      if (r = redef_call(e))
        return r
      end

      if (lt = lib_member_call(receiver_type_of(e), name, e))
        return lt
      end

      # `obj.@x`: the receiver's ivar.
      if name.starts_with?('@') && recv_t
        ivar_owner = @table[recv_t].def_id
        return ivar_owner && @table[recv_t].kind.named? ? lookup_ivar_type(ivar_owner, name, false) : @table.unknown
      end

      recv_t ||= implicit_receiver(e)
      receiver_type = recv_t || implicit_self(e)
      if name == "value" && args.empty? && (rt = @table[receiver_type]).kind.named? && map[rt.def_id.not_nil!].kind.enum?
        return enum_base(rt.def_id.not_nil!)
      end
      res = resolve_call(e)
      rt = @table[receiver_type]
      if name == "new" && rt.kind.metaclass?
        @resolutions[e.id] = res
        return constructor_return(e, res, rt.args[0], block_ret)
      end
      @resolutions[e.id] = res
      if (et = expansion_call_type(e, res))
        return et
      end
      if b = builtin_return(res, receiver_type, name, args)
        @builtin_calls << e.id
        return b
      end
      if (u = type_union_op(receiver_type, name, args))
        return u
      end
      # Crystal intercepts `Tuple#[](int_lit)` and `NamedTuple#[](sym_or_str_lit)`
      # before dispatching to the runtime `def []` / `fetch` overloads.
      if stdlib_candidates?(res) && (ti = structural_literal_index(e, receiver_type, name))
        return ti
      end
      declared = return_type_of(res, block_ret)
      if @table.unknown?(declared)
        # Number operators whose resolved stdlib bodies don't summarise
        # (`Float#//`, macro-generated `Int#/`), then comparisons: `==`,
        # `<`, ... are Bool in practice (declared returns win above).
        # `generated_method` covers a `call`/`arity` resolved to a proc
        # typedef's `Proc` methods: `R` cannot bind through the typedef,
        # so the proc kind answers instead.
        if prim = primitive_op(receiver_type, name, args) || generated_method(receiver_type, name, args)
          @builtin_calls << e.id
          return prim
        end
        return @table.named!("Bool") if COMPARISONS.includes?(name) && args.size == 1 && !res.candidates.empty?
      end
      # Contracts only fill in what resolution could not type, and only
      # for stdlib owners (user code overriding `sum` keeps its type).
      if partially_unknown?(declared) && stdlib_candidates?(res) && (c = contract(e, receiver_type, name, args, block_ret))
        return c
      end
      declared
    end

    # `Foo.new(...)`: a hand-written `self.new` returns what its body
    # does, the `new` generated from an `initialize` the instance, with
    # generic args bound from the arguments (`MyBox.new(1)` →
    # MyBox(Int32)). When no constructor fits, still the instance (the
    # compiler reports the call).
    private def constructor_return(call : HIR::Expr, res : CallResolution, inst : TyId, block_ret : TyId?) : TyId
      return instance_from_initialize(call, inst) if res.candidates.empty?
      types = res.candidates.map do |c|
        if c.item.name == "initialize"
          instance_from_initialize(call, inst)
        else
          declared_return(c, block_ret) || return @table.unknown
        end
      end
      union_or_unknown(types)
    end

    # The `initialize` overloads a `Foo.new(...)` reaches through
    # generated constructors (nil for other calls).
    def initialize_resolution(call : HIR::Expr) : CallResolution?
      return nil unless call.name == "new"
      res = @resolutions[call.id]? || return nil
      inits = res.candidates.select(&.item.name.== "initialize")
      return nil if inits.empty?
      CallResolution.new(res.kind, inits, res.family.select(&.site.item.name.== "initialize"))
    end

    private def instance_from_initialize(call : HIR::Expr, inst : TyId) : TyId
      it = @table[inst]
      return inst unless it.kind.named? && it.args.empty?
      def_id = it.def_id.not_nil!
      tparams = map[def_id].type_params
      return inst if tparams.empty?
      open = @table.named(def_id, tparams.map { |p| @table.type_param(p) })
      gb = generic_bindings(def_id, @table[open].args)
      inits = Constructors.of(map, def_id).select(&.generated?).compact_map do |ctor|
        MethodMatch.new(ctor.site || next, ctor.owner, gb)
      end
      res = resolver.resolve([{open, inits}], call_site(call))
      bindings = {} of String => TyId
      res.candidates.each do |c|
        sig = c.match.site.item.signature || next
        (c.arg_params + c.named_params).each_with_index do |pi, i|
          next unless pi && (r = sig.params[pi].restriction) && (a = c.arg_types[i]?)
          next if @table.unknown?(a) || !sig.params[pi].kind.positional?
          pattern = TypeExprParser.parse(r, @table, c.match.owner, map[c.match.owner].type_params + sig.free_vars)
          Subst.unify(@table, pattern, a, bindings)
        end
      end
      args = tparams.map { |p| bindings[p]? }
      return inst if args.any?(&.nil?)
      @table.named(def_id, args.compact)
    end

    private def receiver_type_of(e : HIR::Expr) : TyId?
      e.receiver.try { |r| operand(r) }
    end

    # Calls into C bindings (c_bindings/*.md): `Lib.fun(...)` returns the
    # fun's declared type (`Void` → Nil), `Lib.var` / `Lib.var = v` a
    # `$var`, and `struct.field` / `struct.field = v` on lib structs and
    # unions the field type. Arguments are not checked: C calls convert
    # them implicitly (`to_unsafe`, numbers), and only the name and the
    # arity matter (variadic funs take any extra). The declaration is
    # recorded as the call's resolution (Unique), so navigation, hover,
    # references and rename treat it like a method.
    private def lib_member_call(recv : TyId?, name : String, e : HIR::Expr) : TyId?
      r = @table[recv || return nil]
      if r.kind.metaclass? && (lt = @table[r.args[0]]).kind.named?
        lib_id = lt.def_id.not_nil!
        return nil unless map[lib_id].kind.lib?
        base = name.rchop('=')
        map[lib_id].members[base]?.try &.each do |site|
          item = site.item
          case item.kind
          when .fun?
            sig = item.signature || next
            n = e.children.size
            next unless n == sig.params.size || (sig.variadic && n >= sig.params.size)
            # `out x` arguments: x is the pointee of the param's type.
            e.children.each_with_index do |c, i|
              ce = @body.expr(c)
              next unless ce.kind.other? && ce.syntax.out? && (tgt = ce.children[0]?)
              pt = sig.params[i]?.try(&.restriction).try { |r| @table[c_type(r, lib_id)] }
              elem = pt && pt.kind.named? && map[pt.def_id.not_nil!].full_name == "Pointer" ? pt.args[0]? : nil
              write_target(tgt, elem || @table.unknown)
            end
            record_c_target(e, site, lib_id, recv.not_nil!)
            ret = sig.return_type || return nil_t
            return ret == "Void" ? nil_t : c_type(ret, lib_id)
          when .c_var?
            record_c_target(e, site, lib_id, recv.not_nil!)
            return c_type(item.detail || next, lib_id)
          end
        end
        return nil
      end
      if r.kind.named?
        owner = r.def_id.not_nil!
        info = map[owner]
        return nil unless info.kind.c_struct? || info.kind.c_union?
        base = name.rchop('=')
        info.members[base]?.try &.each do |site|
          next unless site.item.kind.c_field?
          record_c_target(e, site, owner, recv.not_nil!)
          return c_type(site.item.detail || next, info.namespace || owner)
        end
      end
      nil
    end

    # A C call's declaration as its (unique) resolution.
    private def record_c_target(e : HIR::Expr, site : Semantics::Site, owner : Semantics::TypeId, self_t : TyId) : Nil
      m = MethodMatch.new(site, owner, {} of String => TyId)
      n = e.children.size
      arg_params = Array(Int32?).new(n) { |i| i.as(Int32?) }
      c = CallCandidate.new(m, self_t, arg_params, Array(Int32?).new, Compatibility::Compatible)
      c.compat = Compatibility::Compatible
      @resolutions[e.id] = CallResolution.new(ResolutionKind::Unique, [c], [m])
    end

    # A type written inside a lib (`Point*`, `Size`, `Int32 -> Int32`).
    private def c_type(text : String, scope : Semantics::TypeId) : TyId
      TypeExprParser.parse(text, @table, scope)
    end

    # The def this body belongs to (for `previous_def` and `super`).
    property current_def : Semantics::Site? = nil

    # `previous_def` / `super` (with or without arguments): the def this
    # one redefines, or the same method in the nearest ancestor. Bare
    # forms pass the current def's own arguments.
    private def redef_call(e : HIR::Expr) : TyId?
      name = e.name || return nil
      return nil unless e.receiver.nil? && name.in?("previous_def", "super")
      cur = @current_def || return @table.unknown
      @summaries.try &.note_call_name(cur.item.name)
      owner = @ctx.ns
      sig = cur.item.signature
      class_side = !sig.try(&.receiver).nil?
      metaclass_self = @table[@ctx.self_type].kind.metaclass?
      key = class_side ? "self.#{cur.item.name}" : cur.item.name
      cands = if name == "previous_def"
                (map[owner].members[key]? || [] of Semantics::Site).select do |s|
                  s != cur && s.item.kind.def? && Infer.redefines?(cur, s)
                end.sort_by { |s| {s.file.value, s.item.range.start} }.last(1).map { |s| {s, owner_of(owner, s)} }
              else
                found = [] of {Semantics::Site, Semantics::TypeId}
                map.ancestors(owner).each do |anc|
                  next if anc == owner
                  if (ss = map[anc].members[key]?) && !(defs = ss.select(&.item.kind.def?)).empty?
                    found = defs.map { |s| {s, anc} }
                    break
                  end
                end
                if found.empty? && (class_side || metaclass_self)
                  recv_id = @table[self_for(@ctx.self_type)].def_id || owner
                  all = map.lookup_class_member(recv_id, cur.item.name).select(&.[0].item.kind.def?)
                  if idx = all.index { |(s, _)| s == cur }
                    found = all[(idx + 1)..]
                  elsif class_side
                    found = all.reject { |(_, o)| o == owner }
                  end
                end
                found
              end
      return @table.unknown if cands.empty?
      # Arguments: as written, or the current def's params when bare.
      site = e.text == "()" || !e.children.empty? || !e.named_args.empty? ? call_site(e) : bare_redef_site
      is_class = class_side || metaclass_self
      self_t = is_class ? self_for(@ctx.self_type) : @ctx.self_type
      st = @table[self_t]
      matches = cands.map do |(s, m_owner)|
        bindings = if st.kind.named?
                     is_class ? class_generic_bindings_for(st.def_id.not_nil!, st.args, m_owner) : generic_bindings_for(st.def_id.not_nil!, st.args, m_owner)
                   else
                     {} of String => TyId
                   end
        MethodMatch.new(s, m_owner, bindings, class_method: is_class)
      end
      return_type_of(resolver.resolve([{self_t, matches}], site), e.block.try { |b| block_value(b) })
    end

    # Call site for a bare `super` / `previous_def`: the current def's
    # params, with their current types.
    private def bare_redef_site : CallSite
      args = [] of CallArg
      @body.bindings.each do |b|
        next unless b.kind.param?
        args << CallArg.new(@env[b.id]? || @table.unknown)
      end
      CallSite.new(args, [] of {String, CallArg}, false, false)
    end

    # `A | B` on types (`Class.|`, whose body is `typeof(...)`): the
    # metaclass of the union.
    private def type_union_op(recv : TyId, name : String, args : Array(TyId)) : TyId?
      return nil unless name == "|" && args.size == 1
      a, b = @table[recv], @table[args[0]]
      return nil unless a.kind.metaclass? && b.kind.metaclass?
      @table.metaclass(@table.union([a.args[0], b.args[0]]))
    end

    # Methods the compiler defines without source: `Proc#call` (and `#[]`), `#arity`,
    # `T.allocate` on class/struct metaclasses.
    # (Enum member predicates are items: `Items::Lower#enum_predicates`.)
    private def generated_method(recv : TyId, name : String, args : Array(TyId)) : TyId?
      t = @table[recv]
      if t.kind.metaclass? && name == "allocate" && args.empty?
        inst = @table[t.args[0]]
        if inst.kind.named? && (d = inst.def_id) && (map[d].kind.class? || map[d].kind.struct?)
          return t.args[0]
        end
      end
      # A `lib` typedef answers them through its target: `type Cb =
      # Int32 -> Void` is `Proc(Int32, Void)`, so `cb.call` types like a
      # proc call.
      if name.in?("call", "arity") && t.kind.named? && (d = t.def_id) && (target = typedef_target(d))
        t = @table[target]
      end
      if t.kind.proc? && name.in?("call", "[]")
        return t.args.last
      end
      if t.kind.proc? && name == "arity"
        return @table.named!("Int32")
      end
      nil
    end

    # A `lib` typedef's target as a `Ty` (`type Cb = Int32 -> Void` →
    # `Int32 -> Void`); chained typedefs keep walking (`type Sem2 =
    # Sem`). The superclass ref text is parsed rather than
    # `DefMap#superclass` so generic arguments survive. Nil for a
    # non-typedef.
    private def typedef_target(id : Semantics::TypeId, depth = 0) : TyId?
      return nil unless depth < 4 && map[id].kind.type_def?
      text = map[id].superclass_refs.first?.try(&.[0]) || return nil
      ns = map[id].namespace || Semantics::DefMap::PROGRAM
      target = TypeExprParser.parse(text, @table, ns)
      t = @table[target]
      if t.kind.named? && (d = t.def_id)
        typedef_target(d, depth + 1) || target
      else
        target
      end
    end

    private def structural_literal_index(e : HIR::Expr, recv : TyId, name : String) : TyId?
      return nil unless e.children.size == 1 && e.block.nil? && name.in?("[]", "[]?", "at")
      t = @table[recv]
      if t.kind.union? && t.args.all? { |m| k = @table[m].kind; k.tuple? || k.named_tuple? }
        parts = t.args.map { |m| structural_literal_index(e, m, name).as(TyId?) || return nil }
        return union_or_unknown(parts)
      end
      arg = @body.expr(e.children[0])
      return nil unless arg.kind.literal?
      case t.kind
      when .tuple?
        if arg.syntax.integer? && (i = arg.text.try(&.to_i?))
          i += t.args.size if i < 0
          return t.args[i]? || (name == "[]?" ? nil_t : @table.no_return)
        end
      when .named_tuple?
        if name != "at" && (arg.syntax.symbol_node? || arg.syntax.string_node?) && (key = arg.text)
          if i = t.names.index(key)
            return t.args[i]
          end
          return name == "[]?" ? nil_t : @table.no_return
        end
      end
      nil
    end

    # Stdlib methods whose result type the compiler computes from macros or
    # literal arguments, which summaries cannot see: `Tuple#[]` and
    # `NamedTuple#[]` by literal index or key, `sum`, `flatten`, `zip`.
    # Only applied to stdlib receivers.
    private def contract(e : HIR::Expr, recv : TyId, name : String, args : Array(TyId), block_ret : TyId?) : TyId?
      t = @table[recv]
      # A union of (named) tuples answers per member, joined: unions of
      # tuples stay unions, and indexing gives the per-position union.
      if t.kind.union? && t.args.all? { |m| k = @table[m].kind; k.tuple? || k.named_tuple? }
        parts = t.args.map { |m| contract(e, m, name, args, block_ret).as(TyId?) || return nil }
        return union_or_unknown(parts)
      end
      case t.kind
      when .tuple?
        if args.empty? && e.block.nil?
          case name
          when "size"  then return @table.named!("Int32")
          when "first" then return t.args[0] unless t.args.empty?
          when "last"  then return t.args.last unless t.args.empty?
          end
        end
        # `t[0]` with a literal index: that element (the compiler types
        # tuple indexing by literal per element).
        if name.in?("[]", "[]?", "at") && e.children.size == 1
          arg = @body.expr(e.children[0])
          if arg.kind.literal? && arg.syntax.integer? && (i = arg.text.try(&.to_i?))
            i += t.args.size if i < 0
            if el = t.args[i]?
              return el
            end
            return name == "[]?" ? nil_t : @table.no_return
          end
          return union_or_unknown(t.args) if name == "[]"
        end
      when .named_tuple?
        if args.empty? && e.block.nil?
          case name
          when "size"   then return @table.named!("Int32")
          when "keys"   then return @table.tuple(Array.new(t.args.size) { @table.named!("Symbol") })
          when "values" then return @table.tuple(t.args)
          end
        end
        # `nt[:x]` / `nt["x"]` with a literal key.
        if name.in?("[]", "[]?") && e.children.size == 1
          arg = @body.expr(e.children[0])
          if arg.kind.literal? && (arg.syntax.symbol_node? || arg.syntax.string_node?) && (key = arg.text)
            if i = t.names.index(key)
              return t.args[i]
            end
            return name == "[]?" ? nil_t : @table.no_return
          end
        end
      when .named?
        owner = map[t.def_id.not_nil!].full_name
        elem = enumerable_element(recv)
        case name
        when "sum", "product"
          # `sum` / `sum(&)`: element (or block) type; `sum(initial)`: initial.
          return args[0] if args.size == 1 && !@table.unknown?(args[0])
          return block_ret if block_ret && !@table.unknown?(block_ret)
          return elem if elem && args.empty? && !partially_unknown?(elem)
        when "flatten"
          if owner == "Array" && elem
            return @table.named!("Array", [flatten_element(elem)])
          end
        when "zip"
          if elem && !args.empty? && e.block.nil?
            others = args.map { |a| enumerable_element(a) || @table.unknown }
            return @table.named!("Array", [@table.tuple([elem] + others)])
          end
        end
      end
      nil
    end

    # Unknown, or a generic whose args are unknown (`Array(?)`).
    private def partially_unknown?(t : TyId) : Bool
      return true if @table.unknown?(t)
      ty = @table[t]
      ty.kind.named? && ty.args.any? { |a| @table.unknown?(a) }
    end

    private def stdlib_candidates?(res : CallResolution) : Bool
      return true if res.candidates.empty? && res.family.empty?
      (res.candidates.empty? ? res.family : res.matches).all? do |m|
        STDLIB_OWNERS.includes?(map[m.owner].full_name)
      end
    end

    STDLIB_OWNERS = %w(Tuple NamedTuple Array Hash Enumerable Indexable Iterable Iterator Set Deque Slice StaticArray)

    # Element type of nested arrays, flattened (`Array(Array(Int32) | Int32)`
    # → Int32).
    private def flatten_element(t : TyId, depth = 0) : TyId
      return t if depth > 4
      parts = @table.members(t).map do |m|
        mt = @table[m]
        if mt.kind.named? && map[mt.def_id.not_nil!].full_name == "Array" && mt.args.size == 1
          flatten_element(mt.args[0], depth + 1)
        else
          m
        end
      end
      union_or_unknown(parts)
    end

    INT_TYPES   = %w(Int8 Int16 Int32 Int64 Int128 UInt8 UInt16 UInt32 UInt64 UInt128)
    FLOAT_TYPES = %w(Float32 Float64)
    ARITH       = %w(+ - * &+ &- &*)
    INT_ONLY    = %w(| & ^ unsafe_shl unsafe_shr unsafe_div unsafe_mod)
    COMPARE     = %w(== != < <= > >=)
    COMPARISONS = %w(== != === < <= > >=)
    CONVERSIONS = {"to_i" => "Int32", "to_u" => "UInt32", "to_f" => "Float64"}

    # Number primitives the stdlib declares in `{% for %}` loops
    # (primitives.cr), which the item tree cannot see: binary operators
    # between number types and `to_*` conversions. Unknown argument types
    # stay unknown (Int32 - Float64 is Float64).
    private def primitive_op(recv : TyId, name : String, args : Array(TyId)) : TyId?
      rn = number_name(recv) || return nil
      if args.empty?
        target = CONVERSIONS[name.rchop('!')]? || begin
          suffix = name.rchop('!').lchop?("to_") || return nil
          case suffix
          when /\Ai(\d+)\z/ then "Int#{$1}"
          when /\Au(\d+)\z/ then "UInt#{$1}"
          when /\Af(\d+)\z/ then "Float#{$1}"
          end
        end
        return target.try { |t| (INT_TYPES + FLOAT_TYPES).includes?(t) ? @table.named?(t) : nil }
      end
      return nil unless args.size == 1
      return @table.named!("Bool") if COMPARE.includes?(name)
      r_int = INT_TYPES.includes?(rn)
      an = number_name(args[0])
      if an.nil?
        return nil unless @table.unknown?(args[0])
        # Unknown argument: integer `&+`-style ops and bit ops always return
        # self; `+` does too unless the argument is a float, which is rare
        # enough in integer code that the compiler-like answer is `self`.
        # Floats return self for every arithmetic op.
        return recv if (r_int && (ARITH.includes?(name) || INT_ONLY.includes?(name))) || (!r_int && ARITH.includes?(name) && !name.starts_with?('&'))
        return nil
      end
      a_int = INT_TYPES.includes?(an)
      if ARITH.includes?(name)
        return recv if r_int && a_int
        return recv if !r_int && !name.starts_with?('&')
        return args[0] if r_int && !a_int && !name.starts_with?('&')
      end
      return recv if INT_ONLY.includes?(name) && r_int && a_int
      case name
      when "/"
        # Int / Int is Float64; otherwise the wider float involved.
        return @table.named!("Float64") if r_int && a_int
        return @table.named!(rn == "Float64" || an == "Float64" ? "Float64" : "Float32")
      when "//"
        return recv
      when "%", "remainder"
        return recv unless r_int && !a_int
      when "<=>"
        # Floats can be NaN.
        return r_int && a_int ? @table.named!("Int32") : @table.nilable(@table.named!("Int32"))
      end
      nil
    end

    private def number_name(t : TyId) : String?
      ty = @table[t]
      return nil unless ty.kind.named?
      id = ty.def_id.not_nil!
      # A typedef (`type SemT = Int`) is a number of its target's kind.
      4.times do
        break unless map[id].kind.type_def?
        id = map.superclass(id) || return nil
      end
      n = map[id].full_name
      INT_TYPES.includes?(n) || FLOAT_TYPES.includes?(n) ? n : nil
    end

    # Block argument types of `&.foo` blocks, set when entering them.
    @implicit_args = {} of HIR::ExprId => TyId

    # `xs.map(&.size)`: the receiver of `.size` is the block's argument.
    private def implicit_receiver(call : HIR::Expr) : TyId?
      return nil unless call.syntax.implicit_object_call? && call.receiver.nil?
      parent_id = @parent[call.id]? || return nil
      parent = @body.expr(parent_id)
      if parent.kind.when?
        # `case x; when .nil?`: the receiver is the subject.
        kase = @parent[parent_id]?.try { |k| @body.expr(k) } || return nil
        subj = kase.children[0]?
        return nil unless subj && !@body.expr(subj).kind.nop?
        return @types[subj]? || @table.unknown
      end
      # `&.a.b`: `a` is the receiver of `b`, both implicit_object_calls;
      # the block is above the outermost call of the chain.
      while parent.kind.call? && parent.syntax.implicit_object_call? && parent.receiver == call.id
        call = parent
        parent_id = @parent[call.id]? || return nil
        parent = @body.expr(parent_id)
      end
      # `&.a = v` / `&.a += v`: the assignment sits between the call (its
      # target) and the block.
      if (parent.kind.assign? || parent.kind.op_assign?) && parent.children[0]? == call.id
        parent_id = @parent[parent_id]? || return nil
        parent = @body.expr(parent_id)
      end
      return nil unless parent.syntax.implicit_object_call?
      @implicit_args[parent_id]? || @table.unknown
    end

    # Resolutions of calls, from the last evaluation of each call.
    getter resolutions = {} of HIR::ExprId => CallResolution

    # Union of the viable candidates' declared returns; unknown when any of
    # them has none.
    private def return_type_of(res : CallResolution, block_ret : TyId?) : TyId
      return @table.unknown if res.candidates.empty?
      results = res.candidates.map do |c|
        declared_return(c, block_ret) || return @table.unknown
      end
      union_or_unknown(results)
    end

    # -- macro-call expansion (issue #25, stage 2) -------------------------

    # A call resolving only to macros is typed by expanding it and typing
    # the expansion in the caller's scope. Nil when it does not apply
    # (mixed or non-macro candidates, no tree or expander, or a
    # declaration macro in a file-level type body — `getter`, `record`,
    # whose value is never used); failures answer unknown.
    private def expansion_call_type(e : HIR::Expr, res : CallResolution) : TyId?
      return nil if res.candidates.empty? || !res.candidates.all? { |c| c.match.site.item.kind.macro? }
      expander = @macro_expander || return nil
      tree = @tree || return nil
      ns = @type_body_ns.try(&.call(e.range.start)) || @ctx.ns
      return nil if @type_body_ns && ns != Semantics::DefMap::PROGRAM
      return @table.unknown unless node = expansion_call_node(tree, e.range)
      locals = expansion_locals(e)
      site = res.candidates.first.match.site
      scope = expansion_scope(e) || return nil
      text = expander.call(site, node, @file, locals.map(&.name).to_set, scope)
      text ? type_expansion(text, locals, ns, self_at(e)) : @table.unknown
    end

    # The macro's expansion scope (the compiler's `expansion_scope`): the
    # receiver's instance type for `Di[...]`/`IO::Error.from_errno`
    # calls, else the caller's self type. `@type` and path resolution in
    # the macro body see this, not the macro's owner or the caller ns.
    def expansion_scope(e : HIR::Expr) : TyId?
      if r = e.receiver
        t = type_of(r)
        # An unknown receiver gives no scope at all (unlike a
        # receiverless call, which gets the program).
        return nil if @table[t].kind.unknown?
      else
        t = self_at(e)
        # A top-level caller's scope is the program (compiler prints
        # `main` for `@type.name` there).
        t = @table.named(Semantics::DefMap::PROGRAM) if @table[t].kind.unknown?
      end
      @table[t].kind.metaclass? ? @table[t].args[0] : t
    end

    # Call-site locals visible at *e*. TypeDecl bindings a typed macro
    # argument declares inside the call (`bar Foo, a : Int32`) are not
    # caller locals.
    private def expansion_locals(e : HIR::Expr) : Array(HIR::Binding)
      @body.visible_bindings(e.range.start).reject do |b|
        b.kind.type_decl? && e.range.covers?(b.decl_range)
      end
    end

    # The call CST node for *e*: the innermost `call`, `index_call`, or
    # bare `identifier` whose range equals e's (all call exprs carry the
    # source node's range).
    private def expansion_call_node(tree : Syntax::Tree, range : TextRange) : Syntax::Node?
      node = tree.node_at(range.start, range.end)
      while n = node
        return nil unless n.range == range
        return n if n.kind.call? || n.kind.index_call? || n.kind.identifier?
        node = n.parent
      end
      nil
    end

    # Types *text* in the caller's scope: a synthetic
    # `def __expand(<live caller locals>) <text> end` is inferred with the
    # locals' current types as its params. Identifiers under nested defs
    # are not collected — a def cannot see the caller's locals. Cached and
    # recursion-cut through `Summaries#expansion` keyed on the text.
    private def type_expansion(text : String, locals : Array(HIR::Binding), ns : Semantics::TypeId, self_t : TyId) : TyId
      params = [] of String
      args = [] of TyId
      parse_ok = Syntax::Parser.with_tree(text) do |etree|
        next false if etree.has_error?
        live = {} of String => HIR::BindingId
        locals.each { |b| live[b.name] = b.id }
        etree.root.walk do |n|
          next false if n.kind.method_def? || n.kind.macro_def? || n.kind.fun_def?
          if n.kind.identifier? && (bid = live[n.text]?) && (t = @env[bid]?) && !params.includes?(n.text)
            params << n.text
            args << t
          end
          true
        end
        true
      end
      return @table.unknown unless parse_ok
      type_params = @ctx.type_params
      compute = -> {
        src = "def __expand(#{params.join(", ")})\n#{text}\nend\n"
        Syntax::Parser.with_tree(src) do |dtree|
          next nil.as(Summaries::Summary?) if dtree.has_error?
          def_node = dtree.root.named_children.first?
          next nil.as(Summaries::Summary?) unless def_node && def_node.kind.method_def?
          body = HIR::LowerBody.lower(def_node)
          # `return`/`yield` would bind to the synthetic def, not the caller's.
          next nil.as(Summaries::Summary?) if body.exprs.any? { |x| x.kind.return? || x.kind.yield? }
          inner = Infer.new(body, DefContext.new(ns, self_t, type_params), @table)
          inner.source_loader = @source_loader
          inner.summaries = @summaries
          inner.summary_depth = summary_depth
          inner.summarising = true
          inner.param_args = args
          inner.macro_expander = @macro_expander
          inner.def_body_expander = @def_body_expander
          inner.file = @file
          inner.with_tree(dtree)
          inner.run
          Summaries::Summary.new(inner.opaque_macros? ? @table.unknown : inner.return_type, [] of TyId).as(Summaries::Summary?)
        end
      }
      result = if cache = @summaries
                 file_id = @file.try(&.value.to_i32) || -1
                 cache.expansion(text.hash, ns.value, self_t, args, file_id) { compute.call }.returns
               else
                 compute.call.try(&.returns) || @table.unknown
               end
      # A cut expansion cycle is not a return path.
      result == @table.pending ? @table.unknown : result
    end

    private def block_args(blk : HIR::Expr) : Array(HIR::BindingId)
      # The block expression lives in its own scope (see LowerBody#lower_block).
      return HIR::Body::EMPTY_BINDINGS unless own_scope?(blk)
      @body.block_args(blk.scope)
    end

    @resolver : CallResolver? = nil

    def resolver : CallResolver
      @resolver ||= begin
        r = CallResolver.new(@table)
        r.yields = ->(s : Semantics::Site) { @source_loader ? yields?(s) : false }
        r
      end
    end

    # Overload resolution of a call expression with the argument types
    # inferred for it (operand types from the call's last evaluation).
    def resolve_call(call : HIR::Expr) : CallResolution
      name = call.name || return CallResolution.unresolved
      if s = @summaries
        s.note_call_name(name)
        s.note_call_name("initialize") if name == "new"
      end
      recv_t = call.receiver.try { |r| operand(r) } || implicit_receiver(call)
      receiver = recv_t || implicit_self(call)
      groups = method_groups(receiver, name, allow_private_macro: call.receiver.nil?)
      if groups.empty? && recv_t.nil?
        top = top_level_sites(name)
        groups = [{@table.unknown, top}] unless top.empty?
      end
      site = call_site(call)
      res = resolver.resolve(groups, site)
      recv_t ? forwarded(res, recv_t, name, site) : res
    end

    FORWARD_DEPTH = 3

    # `forward_missing_to target`: when no overload of the receiver's
    # type fits, the compiler repeats the call on the target (even if the
    # name exists: `W#size(Int32)` doesn't stop `w.size`). Followed
    # through up to FORWARD_DEPTH wrappers. A hand-written
    # `macro method_missing` is not followed (it needs macro evaluation).
    private def forwarded(res : CallResolution, recv : TyId, name : String, site : CallSite) : CallResolution
      FORWARD_DEPTH.times do
        return res unless res.candidates.empty?
        recv = forward_target(recv) || return res
        fwd = resolver.resolve(method_groups(recv, name), site)
        res = fwd unless fwd.candidates.empty? && fwd.family.empty?
      end
      res
    end

    # Type of the `forward_missing_to` target of *recv* (a named type),
    # with the receiver's generic arguments: an ivar, or a method with
    # no arguments (`inner`, `self.instance`).
    def forward_target(recv : TyId) : TyId?
      t = @table[recv]
      return nil unless t.kind.named?
      def_id = t.def_id.not_nil!
      mm = map.lookup_member(def_id, "method_missing").find(&.item.kind.macro?) || return nil
      return nil unless mm.item.origin.macro?
      target = mm.item.detail || return nil
      ty = if target.matches?(/\A@\w+\z/)
             Subst.apply(@table, lookup_ivar_type(def_id, target, false), generic_bindings(def_id, t.args))
           elsif m = target.match(/\A(?:self\.)?([a-z_]\w*[?!]?)\z/)
             call_return(recv, m[1], [] of TyId, nil)
           end
      ty unless ty.nil? || @table.unknown?(ty) || ty == recv
    end

    # Call shape with argument types from this inference.
    def call_site(call : HIR::Expr) : CallSite
      args = [] of CallArg
      dsplat = false
      named = [] of {String, CallArg}
      call.children.each do |c|
        a = @body.expr(c)
        case a.kind
        when .splat?
          # `*tuple`: its elements are the arguments; other splats hide
          # the count.
          st = a.children[0]?.try { |x| @table[operand(x)] }
          if st && st.kind.tuple?
            st.args.each { |t| args << CallArg.new(t) }
          else
            args << CallArg.new(@table.unknown, splat: true)
          end
        when .double_splat?
          st = a.children[0]?.try { |x| @table[operand(x)] }
          if st && st.kind.named_tuple?
            st.names.each_with_index { |n, i| named << {n, CallArg.new(st.args[i])} }
          else
            dsplat = true
          end
        else
          args << CallArg.new(operand(c), literal: a.kind.literal? ? a.syntax : nil)
        end
      end
      call.named_args.each do |(n, v)|
        a = @body.expr(v)
        named << {n, CallArg.new(operand(v), literal: a.kind.literal? ? a.syntax : nil)}
      end
      # `x.name = v` / `x.name += v`: the setter's argument is the value
      # (`x.name=(v)`). Operator assignments pass the operation's result,
      # unknown while the target itself is being evaluated.
      if (setter = setter_value(call))
        args << setter
      end
      CallSite.new(args, named, dsplat, !call.block.nil?)
    end

    private def setter_value(call : HIR::Expr) : CallArg?
      # `x.name = v`, and `&.name = v` in a short block.
      return nil unless (call.syntax.assign_call? || (call.syntax.implicit_object_call? && call.name.try(&.ends_with?('=')))) && call.children.empty?
      parent = @parent[call.id]? || return nil
      p = @body.expr(parent)
      return nil unless (p.kind.assign? || p.kind.op_assign?) && p.children[0]? == call.id
      if p.kind.assign? && (v = p.children[1]?)
        a = @body.expr(v)
        CallArg.new(@types[v]? || @table.unknown, literal: a.kind.literal? ? a.syntax : nil)
      else
        CallArg.new(@table.unknown)
      end
    end

    # Methods named *name* per receiver member type: instance methods for
    # instance types, `self.` methods (and `extend`ed modules) for
    # metaclasses. Unknown receivers have no groups.
    def method_groups(receiver_type : TyId, name : String, allow_private_macro : Bool = true) : Array({TyId, Array(MethodMatch)})
      if s = @summaries
        s.note_call_name(name)
        s.note_call_name("initialize") if name == "new"
      end
      without_redefined(method_groups_all(receiver_type, name, allow_private_macro))
    end

    # Drops defs that a later def with the same restrictions redefines in
    # the same type (reopened classes, `previous_def` chains): the
    # compiler keeps only the last one.
    private def without_redefined(groups : Array({TyId, Array(MethodMatch)})) : Array({TyId, Array(MethodMatch)})
      return groups if groups.all? { |(_, ms)| ms.size <= 1 }
      groups.map do |(self_t, ms)|
        next {self_t, ms} if ms.size <= 1
        kept = ms.reject do |m|
          ms.any? { |o| o != m && o.owner == m.owner && Infer.redefines?(o.site, m.site) }
        end
        {self_t, kept}
      end
    end

    # Does *later* redefine *earlier* (same owner type checked by caller)?
    # The compiler's key: positional restrictions (defaults ignored), the
    # splat/double-splat/block shape, and required named params.
    def self.redefines?(later : Semantics::Site, earlier : Semantics::Site) : Bool
      return false unless later.item.name == earlier.item.name && later.item.kind == earlier.item.kind
      return false unless Infer.declared_after?(later, earlier)
      ls = later.item.signature || return false
      es = earlier.item.signature || return false
      return false unless (ls.receiver.nil?) == (es.receiver.nil?)
      redef_key(ls) == redef_key(es)
    end

    # Positional params up to the first defaulted one (later defaulted
    # params can be omitted, so `f(x, y = 1)` redefines `f(x)`), the
    # splat/double-splat/block shape, and required named params.
    def self.redef_key(sig : Items::Signature) : Array(String)
      key = [] of String
      splat = sig.params.index(&.kind.splat?)
      defaulted = false
      sig.params.each_with_index do |p, i|
        case p.kind
        in .positional?
          if splat && i > splat
            key << "named:#{p.call_name}:#{p.restriction}" if p.default.nil?
          elsif p.default
            defaulted = true
          elsif !defaulted
            key << "pos:#{p.restriction}"
          end
        in .splat?        then key << "*#{p.name ? "" : "marker"}:#{p.restriction}"
        in .double_splat? then key << "**"
        in .block?        then key << "&"
        end
      end
      key
    end

    # Source order within a file; across files the DefMap's file order
    # (which follows the require closure only approximately).
    def self.declared_after?(a : Semantics::Site, b : Semantics::Site) : Bool
      a.file == b.file ? a.item.range.start > b.item.range.start : a.file.value > b.file.value
    end

    private def method_groups_all(receiver_type : TyId, name : String, allow_private_macro : Bool = true) : Array({TyId, Array(MethodMatch)})
      groups = [] of {TyId, Array(MethodMatch)}
      @table.each_member(receiver_type) do |member|
        t = @table[member]
        ms = [] of MethodMatch
        case t.kind
        when .named?
          def_id = t.def_id.not_nil!
          map.lookup_member(def_id, name).each do |site|
            next unless site.item.kind.def? || site.item.kind.macro?
            next unless member_macro_visible?(site, allow_private_macro)
            owner = owner_of(def_id, site)
            ms << MethodMatch.new(site, owner, generic_bindings_for(def_id, t.args, owner))
          end
          # A call on an abstract class with no matching member dispatches
          # to every concrete descendant that defines it (the compiler
          # rejects a program where one lacks it; those are skipped).
          if ms.empty? && map.abstract?(def_id)
            impls = [] of {TyId, Array(MethodMatch)}
            too_many = false
            map.descendants(def_id).each do |d|
              next if map.abstract?(d)
              sites = map.lookup_member(d, name).select do |s|
                (s.item.kind.def? || s.item.kind.macro?) && member_macro_visible?(s, allow_private_macro) && !s.item.signature.try(&.is_abstract)
              end
              next if sites.empty?
              info = map[d]
              sub = @table.named(d, info.type_params.map { |p| @table.type_param(p) })
              impls << {sub, sites.map { |s| owner = owner_of(d, s); MethodMatch.new(s, owner, generic_bindings_for(d, [] of TyId, owner)) }}
              if impls.size > MAX_VIRTUAL
                too_many = true
                break
              end
            end
            impls.each { |g| groups << g } unless too_many
          end
        when .tuple?, .named_tuple?, .proc?
          # Structural types resolve through their nominal type
          # (`{Int32}` → `Tuple`). Splat type params cannot be bound
          # positionally, so own params stay unknown — except `Proc`'s
          # `R` (the proc's return type) and `Tuple`'s `T` (the element
          # union used by `Union(*T)` and `Indexable(Union(*T))`).
          def_id = Types.structural_def(map, t) || next
          bindings = generic_bindings(def_id, [] of TyId).dup
          if t.kind.proc? && !t.args.empty?
            bindings["R"] = t.args.last
          elsif t.kind.tuple? && !t.args.empty?
            bindings["T"] = union_or_unknown(t.args)
          end
          map.lookup_member(def_id, name).each do |site|
            next unless site.item.kind.def? || site.item.kind.macro?
            next unless member_macro_visible?(site, allow_private_macro)
            ms << MethodMatch.new(site, owner_of(def_id, site), bindings)
          end
        when .metaclass?
          inst = @table[t.args[0]]
          next unless inst.kind.named?
          def_id = inst.def_id.not_nil!
          if name == "new"
            # Hand-written and generated (`initialize`) constructors.
            Constructors.of(map, def_id).each do |ctor|
              ms << MethodMatch.new(ctor.site || next, ctor.owner, generic_bindings_for(def_id, inst.args, ctor.owner),
                class_method: !ctor.generated?)
            end
            map.superclass_chain(def_id).each do |tid|
              map.extends(tid).reverse_each do |ext|
                map.ancestors(ext).each do |anc|
                  map[anc].members["new"]?.try &.each do |site|
                    next unless site.item.kind.def? || site.item.kind.macro?
                    next unless member_macro_visible?(site, allow_private_macro)
                    ms << MethodMatch.new(site, anc, class_generic_bindings_for(def_id, inst.args, anc),
                      class_method: true)
                  end
                end
              end
            end
          else
            class_members = map.lookup_class_member(def_id, name)
            class_members.each do |(site, owner)|
              next unless site.item.kind.def? || site.item.kind.macro?
              next unless member_macro_visible?(site, allow_private_macro)
              ms << MethodMatch.new(site, owner, class_generic_bindings_for(def_id, inst.args, owner),
                class_method: true)
            end
            # Macros are metaclass members in the compiler (`Type#lookup_macro`
            # walks the instance parents); here they are instance members, so a
            # type-body call (`namespace :dian`) only finds them this way. That
            # walk stops at a type that defines the method: the nearer level
            # wins and a macro wins at its own level. `self.` defs count;
            # extended modules are not on that path.
            macros = macro_sites(def_id, name, allow_private_macro).map do |site, owner|
              MethodMatch.new(site, owner, generic_bindings_for(def_id, inst.args, owner))
            end
            unless macros.empty?
              ancestors = map.ancestors(def_id)
              level = ->(owner : Semantics::TypeId) { ancestors.index(owner) || ancestors.size }
              macro_level = macros.min_of { |m| level.call(m.owner) }
              def_level = class_members.select { |(s, _)| s.item.kind.def? }
                .compact_map { |(_, o)| ancestors.index(o) }
                .min?
              if def_level.nil? || macro_level <= def_level
                ms = macros
              end
            end
          end
          # A type is also a `Class` instance (`Foo.name`, `Foo.class`).
          if ms.empty? && (cls = map.lookup_path("::Class"))
            map.lookup_member(cls, name).each do |site|
              next unless site.item.kind.def? || site.item.kind.macro?
              next unless member_macro_visible?(site, allow_private_macro)
              ms << MethodMatch.new(site, owner_of(cls, site), {} of String => TyId)
            end
            unless ms.empty?
              groups << {member, ms}
              next
            end
          end
        end
        groups << {self_for(member), ms} unless ms.empty?
      end
      groups
    end

    # A `private macro` on a type is callable without an explicit receiver
    # (including from reopened definitions in other files), but not with an
    # explicit receiver (`Foo.priv_macro`).
    private def member_macro_visible?(site : Semantics::Site, allow_private_macro : Bool) : Bool
      allow_private_macro || !(site.item.kind.macro? && site.item.visibility.private?)
    end

    # A top-level `private macro` (`PROGRAM`) is file-private in Crystal
    # (`Program#file_module`).
    private def top_level_macro_visible?(site : Semantics::Site, anc : Semantics::TypeId) : Bool
      return true unless anc == Semantics::DefMap::PROGRAM
      return true unless site.item.kind.macro? && site.item.visibility.private?
      file = @file
      file.nil? || site.file == file
    end

    # The macros named *name* visible from a type body or a type receiver:
    # the instance ancestors' macros, then `Object`'s for a module (the
    # compiler's `Type#lookup_macro` and `Call#in_macro_target`). Only
    # macros: instance defs are not callable there.
    private def macro_sites(def_id : Semantics::TypeId, name : String, allow_private_macro : Bool = true) : Array({Semantics::Site, Semantics::TypeId})
      result = [] of {Semantics::Site, Semantics::TypeId}
      map.lookup_member(def_id, name).each do |site|
        next unless site.item.kind.macro? && member_macro_visible?(site, allow_private_macro)
        owner = owner_of(def_id, site)
        result << {site, owner} unless result.any? { |(s, _)| s == site }
      end
      if map[def_id].kind.module? && (obj = map.lookup_path("::Object"))
        map.lookup_member(obj, name).each do |site|
          next unless site.item.kind.macro? && member_macro_visible?(site, allow_private_macro)
          owner = owner_of(obj, site)
          result << {site, owner} unless result.any? { |(s, _)| s == site }
        end
      end
      result
    end

    # Top-level defs and macros named *name*, then those of modules
    # included at the top level (`include Spec::Methods` gives `describe`,
    # `it`), nearest first: the program's own defs, then the last include.
    # Instance methods only (a module's `def self.x` is not included).
    def top_level_sites(name : String) : Array(MethodMatch)
      result = [] of MethodMatch
      map.ancestors(Semantics::DefMap::PROGRAM).each do |anc|
        sites = map[anc].members[name]? || next
        sites.each do |s|
          next unless s.item.kind.def? || s.item.kind.macro?
          next unless top_level_macro_visible?(s, anc)
          result << MethodMatch.new(s, anc, {} of String => TyId)
        end
        # Nearer declarations shadow included ones of the same name.
        break unless result.empty?
      end
      result
    end

    # The ancestor that declares *site* (for parsing its types).
    private def owner_of(start : Semantics::TypeId, site : Semantics::Site) : Semantics::TypeId
      map.ancestors(start).find { |a| map[a].sites.any? { |s| s.file == site.file && s.item.range.covers?(site.item.range) } } || start
    end

    # Generic params of *def_id* bound to *args* (`Array(T)` + `[String]`
    # → T = String), plus bindings inherited through generic superclasses
    # and includes such as `Indexable(T)`.
    private def generic_bindings(def_id : Semantics::TypeId, args : Array(TyId)) : Hash(String, TyId)
      @table.generic_bindings(def_id, args)
    end

    private def generic_bindings_for(def_id : Semantics::TypeId, args : Array(TyId), ancestor : Semantics::TypeId) : Hash(String, TyId)
      @table.generic_bindings_for(def_id, args, ancestor)
    end

    private def class_generic_bindings_for(def_id : Semantics::TypeId, args : Array(TyId), ancestor : Semantics::TypeId) : Hash(String, TyId)
      @table.class_generic_bindings_for(def_id, args, ancestor)
    end

    # Block arg types from `& : T, U -> R` / `&block : T -> R` restrictions,
    # else from the `yield`s in the method body (shallow summary).
    private def block_types_for(cands : Array(CallCandidate), block_ret : TyId? = nil) : Array(TyId)
      cands.each do |c|
        m = c.match
        sig = m.site.item.signature || next
        bp = sig.params.find(&.kind.block?)
        r = bp.try(&.restriction)
        unless r
          ts = yield_summary(m, c.self_type, c, block_ret)
          return ts unless ts.empty?
          next
        end
        tparams = CallResolver.signature_tparams(map, @table, m.owner, sig, m.bindings)
        t = TypeExprParser.parse(r, @table, m.owner, tparams, c.self_type)
        pt = @table[t]
        next unless pt.kind.proc?
        # Unbound `forall` vars stay open (`U` of `each_with_object` without
        # an argument type); the owner's own params (`T` inside Array) are
        # meaningful there.
        bindings = arg_bindings(c)
        return pt.args[0...-1].map do |a|
          x = Subst.apply(@table, a, bindings)
          # Keep open vars inside generic code (`forall U` callers can still
          # read `U`); only the def's own unbound vars become unknown when
          # the caller has no type params of that name.
          sig.free_vars.any? { |fv| mentions_param?(x, fv) && !@ctx.type_params.includes?(fv) } ? @table.unknown : x
        end
      end
      [] of TyId
    end

    private def mentions_param?(t : TyId, name : String) : Bool
      ty = @table[t]
      return ty.param == name if ty.kind.type_param?
      ty.args.any? { |x| mentions_param?(x, name) }
    end

    # Receiver bindings plus `forall` vars bound from the restrictions of
    # the parameters the arguments went to. For a class method of a bare
    # generic (`#open_owner_params`) the owner's params are bound the same
    # way; those still unbound stay open with *keep_open* (the block's
    # value may bind them), else unknown as in the receiver.
    private def arg_bindings(c : CallCandidate, keep_open = false) : Hash(String, TyId)
      m = c.match
      bindings = m.bindings.dup
      sig = m.site.item.signature || return bindings
      open = open_owner_params(c)
      return bindings if sig.free_vars.empty? && open.nil?
      open.try &.each { |p| bindings.delete(p) }
      sig.free_vars.each { |p| bindings.delete(p) }
      tparams = CallResolver.signature_tparams(map, @table, m.owner, sig, m.bindings)
      (c.arg_params + c.named_params).each_with_index do |pi, i|
        next unless pi && (r = sig.params[pi].restriction) && (a = c.arg_types[i]?)
        next if sig.params[pi].kind.double_splat?
        pattern = TypeExprParser.parse(r, @table, m.owner, tparams, c.self_type)
        Subst.unify(@table, pattern, as_ancestor(a, pattern), bindings)
      end
      close_owner_params(c, bindings) unless keep_open
      bindings
    end

    # Open owner params left unbound become unknown; all of them when an
    # argument has no type: other overloads may fit too, and one binding
    # T from the wrong argument would be a wrong answer (`Slice.new(msg,
    # n)` with an unknown `msg` also fits `new(size, value : T)`).
    private def close_owner_params(c : CallCandidate, bindings : Hash(String, TyId)) : Nil
      open = open_owner_params(c) || return
      ambiguous = c.arg_types.any? { |t| @table.unknown?(t) }
      open.each { |p| bindings[p] = @table.unknown if ambiguous || !bindings.has_key?(p) }
    end

    # Owner params of a class method called on a bare generic
    # (`Array.new(3) { "x" }`, `Pointer.malloc(3, 1)`; not
    # `Array(String).new`): the receiver leaves them unknown, the
    # arguments and the block's value bind them. Only for a def of the
    # receiver's own type.
    private def open_owner_params(c : CallCandidate) : Array(String)?
      sig = c.match.site.item.signature || return nil
      return nil unless sig.receiver || c.match.class_method
      st = @table[c.self_type]
      return nil unless st.kind.named? && st.args.empty? && st.def_id == c.match.owner
      params = map[c.match.owner].type_params
      params.empty? ? nil : params
    end

    # *actual* seen as the generic ancestor that *pattern* names, so that
    # `Indexable(T)` binds T from an `Array(Int32)` (`include
    # Indexable(T)`). Unchanged when that isn't an ancestor.
    private def as_ancestor(actual : TyId, pattern : TyId) : TyId
      a, p = @table[actual], @table[pattern]
      if a.kind.metaclass? && p.kind.metaclass?
        inner = as_ancestor(a.args[0], p.args[0])
        return inner == a.args[0] ? actual : @table.metaclass(inner)
      end
      return actual unless a.kind.named? && p.kind.named?
      aid = a.def_id.not_nil!
      pid = p.def_id.not_nil!
      if aid == pid
        return actual unless a.args.size == p.args.size && !a.args.empty?
        mapped = a.args.zip(p.args).map { |x, y| as_ancestor(x, y) }
        return mapped == a.args ? actual : @table.named(aid, mapped)
      end
      return actual unless map.ancestors(aid).includes?(pid)
      gb = generic_bindings_for(aid, a.args, pid)
      @table.named(pid, map[pid].type_params.map { |tp| gb[tp]? || @table.unknown })
    end

    # `self` of an open-owner call with *bindings* (`#free_var_bindings`)
    # applied; nil while a param is unknown.
    private def bound_self(c : CallCandidate, bindings : Hash(String, TyId)) : TyId?
      params = open_owner_params(c) || return nil
      args = params.map { |p| bindings[p]?.try { |t| @table.unknown?(t) ? nil : t } || return nil }
      @table.named(c.match.owner, args)
    end

    # Return type of one candidate, with generic and `forall` substitution.
    private def declared_return(c : CallCandidate, block_ret : TyId?) : TyId?
      m = c.match
      item = m.site.item
      sig = item.signature || return nil
      owner = map[m.owner]
      self_t = c.self_type
      text = sig.return_type
      if text.nil? && sig.is_abstract
        # An abstract def without a return type returns what its
        # implementations in concrete subtypes do.
        return virtual_return(c, block_ret)
      end
      # The `new` generated from an `initialize` (a union of metaclasses
      # as the receiver: `klass.new(...)`): the instance.
      return self_t if item.name == "initialize" && sig.receiver.nil?
      if text.nil?
        # `getter x = [] of T` (directly in source or emitted by a user macro
        # such as Lucky's `needs`): look up the backing ivar on the concrete
        # receiver first (so abstract base-class accessors find subclass ivars),
        # falling back to `m.owner`.
        if item.builtin_macro_item? && sig.params.empty? && item.name[0].letter?
          class_var = !sig.receiver.nil?
          ivar = (class_var ? "@@" : "@") + item.name.rstrip("?!")
          st = @table[self_t]
          recv_id = st.kind.named? ? st.def_id : nil
          t = @table.unknown
          bindings = m.bindings
          if recv_id && recv_id != m.owner
            sub = lookup_ivar_type(recv_id, ivar, class_var)
            unless @table.unknown?(sub)
              t = sub
              bindings = generic_bindings(recv_id, st.args)
            end
          end
          t = lookup_ivar_type(m.owner, ivar, class_var) if @table.unknown?(t)
          return Subst.apply(@table, t, bindings) unless @table.unknown?(t)
        end
        # `def self.new` returns what its body does (`"custom"`). Bodies
        # that end in `new(...)` / `allocate` (the stdlib's) summarise as
        # the owner's instance, often with generic args left open: those
        # take `self` with the args bound from the call.
        if item.name == "new" && !primitive_name(item)
          t = summary(c, block_ret).returns
          unless t == @table.pending || @table.unknown?(t) || @table[self_for(t)].def_id == @table[self_t].def_id
            r = Subst.apply(@table, t, free_var_bindings(c, block_ret))
            return r unless still_open?(r)
          end
          return bound_self(c, free_var_bindings(c, block_ret)) || self_t
        end
        # Compiler primitives have empty bodies: their type is known here
        # or not at all (an empty body would summarise as Nil).
        if prim = primitive_name(item)
          return primitive_return(prim, c)
        end
        # Unannotated def: summary of its body for this call shape.
        t = summary(c, block_ret).returns
        return t if t == @table.no_return || t == @table.pending
        return nil if @table.unknown?(t)
        r = Subst.apply(@table, t, free_var_bindings(c, block_ret))
        return still_open?(r) ? nil : r
      end
      tparams = CallResolver.signature_tparams(map, @table, m.owner, sig, m.bindings)
      ret = TypeExprParser.parse(text, @table, m.owner, tparams, self_t)
      # `def f : Void` returns nil (the compiler's `Void` return).
      return nil_t if ret == @table.void
      declared = Subst.apply(@table, ret, free_var_bindings(c, block_ret))
      return nil if still_open?(declared)
      # An abstract def with an annotation narrows to the join of its
      # implementations' returns when the annotation could be narrowed
      # (`abstract def area : Number` with Float64 impls gives Float64);
      # otherwise the annotation.
      if sig.is_abstract
        if narrowed_by_body?(declared) && (vr = virtual_return(c, block_ret)) &&
           !@table.unknown?(vr) && !still_open?(vr) && !bare_generic?(vr) &&
           subtypes?(vr, declared) && !subtype?(declared, vr)
          return vr
        end
        return declared
      end
      # The annotation is a restriction: the compiler gives the call the
      # body's type when that one is narrower (`def f : Number; 1; end`
      # is Int32 at the call). A compiler fact has the body the compiler
      # typed, when it could be exported; expanded macro defs carry bodies
      # via exact source, `ExpansionStore`, or an attached compiler fact.
      # Summarising every annotated def would blow the summary budget, so
      # only when the annotation can be narrowed: a named type with subtypes,
      # or a union with 2+ non-nil members or a `T?` whose T has subtypes
      # (nothing narrower exists otherwise). A body naming a bare generic
      # (`@raw.as?(Hash)`) keeps the annotation.
      if item.kind.def? && body_source?(item) && narrowed_by_body?(declared) && body_statements?(m.site) && !overridden_below?(c)
        body = Subst.apply(@table, summary(c, block_ret).returns, free_var_bindings(c, block_ret))
        if !still_open?(body) && !@table.unknown?(body) && !bare_generic?(body) && subtypes?(body, declared) && !subtype?(declared, body)
          return body
        end
      end
      declared
    end

    # A def whose body a summary can read: written in a file, expanded by the
    # declaration macro evaluator (exact source, expansion text, or attached
    # compiler fact), or a compiler fact that carries the materialised body.
    private def body_source?(item : Items::Item) : Bool
      return true if item.origin.source?
      return !item.fact_body.nil? if item.origin.compiler?
      return true if item.origin.macro? && !item.builtin_macro_item? && (item.exact_source? || !item.expansion.nil? || map.attached_facts.has_key?(item.object_id))
      false
    end

    # `:pointer_malloc` of `@[Primitive(:pointer_malloc)]`.
    private def primitive_name(item : Items::Item) : String?
      item.annotations.each do |a|
        if m = a.match(/\A:{0,2}Primitive\(:(\w+)/)
          return m[1]
        end
      end
      nil
    end

    # Types of the primitives declared without a return type (the others
    # use their declared one).
    private def primitive_return(prim : String, c : CallCandidate) : TyId?
      self_t = c.self_type
      case prim
      when "class"
        # Per receiver member: `(Int32 | String).class` is a union of
        # metaclasses; `self_type` is one member already. A metaclass's
        # class is `Class`.
        st = @table[self_t]
        return nil if st.kind.unknown?
        st.kind.metaclass? ? @table.named?("Class") : @table.metaclass(self_t)
      when "pointer_malloc", "pointer_new"
        self_t
      end
    end

    MAX_VIRTUAL = 8

    # Join of the returns of an abstract def's implementations in the
    # descendants of the receiver type (at most MAX_VIRTUAL of them).
    private def virtual_return(c : CallCandidate, block_ret : TyId?) : TyId?
      recv = @table[c.self_type]
      return nil unless recv.kind.named?
      name = c.match.site.item.name
      class_side = !!(c.match.site.item.signature.try(&.receiver) || c.match.class_method)
      impls = [] of TyId
      map.descendants(recv.def_id.not_nil!).each do |d|
        info = map[d]
        site, site_owner = if class_side
                             map.lookup_class_member(d, name).find { |(s, _)| s.item.kind.def? && !s.item.signature.try(&.is_abstract) } || next
                           else
                             sites = info.members[name]? || next
                             s = sites.find { |x| x.item.kind.def? && !x.item.signature.try(&.is_abstract) } || next
                             {s, d}
                           end
        sub = @table.named(d, info.type_params.map { |p| @table.type_param(p) })
        bindings = class_side ? class_generic_bindings_for(d, [] of TyId, site_owner) : generic_bindings(d, [] of TyId)
        cand = resolver.bind(MethodMatch.new(site, site_owner, bindings, class_method: class_side), sub,
          CallSite.new(c.arg_types[0, c.arg_params.size].map { |t| CallArg.new(t) }, [] of {String, CallArg}, false, !block_ret.nil?)) || next
        t = declared_return(cand, block_ret) || return nil
        impls << t
        return nil if impls.size > MAX_VIRTUAL
      end
      impls.empty? ? nil : union_or_unknown(impls)
    end

    # Receiver and argument bindings, plus `forall` vars bound from the
    # block's value (`& : T -> U`).
    private def free_var_bindings(c : CallCandidate, block_ret : TyId?) : Hash(String, TyId)
      open = open_owner_params(c)
      bindings = arg_bindings(c, keep_open: true)
      m = c.match
      sig = m.site.item.signature || return bindings
      if (!sig.free_vars.empty? || open) && block_ret && (bp = sig.params.find(&.kind.block?)) && (r = bp.restriction)
        tparams = CallResolver.signature_tparams(map, @table, m.owner, sig, m.bindings)
        pt = TypeExprParser.parse(r, @table, m.owner, tparams, c.self_type)
        if @table[pt].kind.proc?
          ret_pat = @table[pt].args.last
          Subst.unify(@table, ret_pat, as_ancestor(block_ret, ret_pat), bindings)
        end
      end
      close_owner_params(c, bindings)
      bindings
    end

    # A type param left after substitution that is not one of the current
    # body's own type params (`T` inside `Array(T)` code is meaningful;
    # an unbound `U` from a callee's `forall` is not).
    private def still_open?(t : TyId) : Bool
      ty = @table[t]
      return !@ctx.type_params.includes?(ty.param.not_nil!) if ty.kind.type_param?
      ty.args.any? { |x| still_open?(x) }
    end

    # `self` in a method's signature: the receiver instance type.
    private def self_for(receiver_type : TyId) : TyId
      t = @table[receiver_type]
      t.kind.metaclass? ? t.args[0] : receiver_type
    end

    # Whether a narrower body type is possible. A named annotation can
    # narrow when it has subtypes in this program (`Number` has Int32,
    # `Marten::Conf::Settings` has its namespaces). A union annotation can
    # narrow when it has 2+ non-nil members (`Int32 | String`), or when a
    # non-nil member has subtypes (`Base?` with `Foo < Base`). A concrete
    # leaf type cannot be narrowed (`Foo?` keeps its annotation).
    private def narrowed_by_body?(declared : TyId) : Bool
      Infer.narrowed_by_body?(@table, declared)
    end

    protected def self.narrowed_by_body?(table : TypeTable, declared : TyId) : Bool
      ty = table[declared]
      if ty.kind.union?
        non_nil = table.members(declared).reject { |m| table.nil_type?(m) }
        return true if non_nil.size >= 2
        return non_nil.any? { |m| named_with_subtypes?(table, m) }
      end
      named_with_subtypes?(table, declared)
    end

    # A named type with subtypes in this program: something narrower than
    # the annotation exists.
    private def self.named_with_subtypes?(table : TypeTable, t : TyId) : Bool
      ty = table[t]
      return false unless ty.kind.named?
      id = ty.def_id || return false
      !table.def_map.subtypes(id).empty?
    end

    # Whether a descendant of the receiver's type overrides the called
    # def (own defs, included modules, reopenings and macro-generated
    # overrides count). Inference does not tell an exact receiver from a
    # virtual one, and an override's body may return another subtype of
    # the annotation; the annotation covers all of them.
    private def overridden_below?(c : CallCandidate) : Bool
      # A top-level def has no receiver to override it through; its call
      # sites bind an unknown self type.
      return false if c.match.owner == Semantics::DefMap::PROGRAM
      recv = @table[c.self_type]
      return true unless recv.kind.named?
      name = c.match.site.item.name
      class_side = !!(c.match.site.item.signature.try(&.receiver) || c.match.class_method)
      key = class_side ? "self.#{name}" : name
      overridden_below?(recv.def_id.not_nil!, key)
    end

    # Whether a descendant of *recv_id* defines *key* beyond the defs
    # *recv_id* itself offers (the cached core of the candidate check).
    private def overridden_below?(recv_id : Semantics::TypeId, key : String) : Bool
      k = {recv_id, key}
      @overridden_below.fetch(k) do
        @overridden_below[k] = Infer.overridden_below?(map, recv_id, key)
      end
    end

    protected def self.overridden_below?(map : Semantics::DefMap, recv_id : Semantics::TypeId, key : String) : Bool
      if key.starts_with?("self.")
        name = key[5..]
        visible = map.lookup_class_member(recv_id, name).map(&.[0])
        map.descendants(recv_id).any? do |d|
          map.lookup_class_member(d, name).any? { |(s, _)| s.item.kind.def? && !visible.includes?(s) }
        end
      else
        visible = map.lookup_member(recv_id, key)
        map.descendants(recv_id).any? do |d|
          map.lookup_member(d, key).any? { |s| s.item.kind.def? && !visible.includes?(s) }
        end
      end
    end

    # Whether the def at *site* has a body with statements. A stub
    # (`def f : T` with nothing in it, as the spec prelude writes) has no
    # body type to prefer over the annotation.
    private def body_statements?(site : Semantics::Site) : Bool
      node = @source_loader.try(&.call(site)) || return false
      body = node.field(Syntax::Field::Body) || return false
      body.named_children.any? { |c| !c.kind.comment? }
    end

    # Summary of a candidate's body for this call: params without a
    # restriction take the argument types bound to them.
    # *for_yields*: the caller wants the yield (block argument) types,
    # which depend on the argument types more than on the block value.
    private def summary(c : CallCandidate, block_ret : TyId? = nil, for_yields = false) : Summaries::Summary
      cache = @summaries || return Summaries::Summary.new(@table.unknown, [] of TyId)
      loader = @source_loader || return cache.unknown_summary
      m = c.match
      sig = m.site.item.signature
      return cache.unknown_summary if sig.try(&.is_abstract)
      args = [] of TyId
      defaults = [] of TyId
      omitted = [] of Int32
      if sig
        args = Array(TyId).new(sig.params.size, @table.unknown)
        defaults = Array(TyId).new(sig.params.size, @table.unknown)
        bound = Set(Int32).new
        (c.arg_params + c.named_params).each_with_index do |pi, i|
          next unless pi
          bound << pi
          next unless t = c.arg_types[i]?
          next unless sig.params[pi].kind.positional?
          # Restricted params also take the argument type: the compiler
          # instantiates the def for it (`other : Int::Primitive` with an
          # Int32 argument is an Int32 inside), when it definitely fits.
          if sig.params[pi].restriction
            next if @table.unknown?(t)
            rt = resolver.restriction(c, pi) || next
            # Without autocasting: `x : Int64` called with an Int32 is an
            # Int64 inside.
            next unless resolver.matches_exactly(t, rt).compatible?
          end
          args[pi] = t
        end
        # `*xs` / `**opts`: the tuple of the arguments they collect (only
        # when the call's shape is known: no splatted arguments).
        splat_param_types(c, sig).each { |pi, t| args[pi] = t }
        # Omitted params with defaults: let `inner`'s lowered default
        # expressions flow into their parameter bindings (only when no
        # splat/double-splat hides whether the param was supplied).
        if c.structural.compatible?
          sig.params.each_with_index do |p, i|
            next if bound.includes?(i) || !p.kind.positional? || p.default.nil?
            omitted << i
          end
        end
      end
      # The block's value is part of the call shape (`reduce`'s memo). Over
      # the shape cap, yield types fall back to the argument types alone;
      # return types keep the block value (and omitted defaults) instead,
      # since without it `yield` is Pending and `if v; yield v; end` would
      # summarise to Nil.
      known_block = block_ret && !@table.unknown?(block_ret) && block_ret != @table.pending ? block_ret : nil
      shape = known_block ? args + [known_block] : args
      fallback = known_block ? (for_yields ? args : defaults + [known_block]) : nil
      fallback_omitted = known_block && !for_yields ? omitted : nil
      # `def self.x` and `extend`ed module class-method bodies run on the
      # metaclass (`self.new`, sibling class methods); `c.self_type` is the
      # instance for signatures. Key the summary by `body_self` so a module
      # both `include`d and `extend`ed on the same type gets distinct entries.
      is_class_method = !!(sig.try(&.receiver) || m.class_method)
      body_self = if is_class_method && !@table.unknown?(c.self_type) && !@table[c.self_type].kind.metaclass?
                    @table.metaclass(c.self_type)
                  else
                    c.self_type
                  end
      cache.get(m.site, body_self, shape, fallback: fallback, omitted: omitted, fallback_omitted: fallback_omitted) do |eff_args, eff_omitted|
        node = loader.call(m.site) || next nil
        owner = map[m.owner]
        # Type params the receiver carries from the caller (`Pointer(UC)`
        # inside a `forall UC` def) are meaningful in the callee too.
        tparams = owner.type_params + (sig.try(&.free_vars) || [] of String)
        param_names(c.self_type, tparams)
        ctx = DefContext.new(m.owner, body_self, tparams)
        n = sig.try(&.params.size) || 0
        pargs = positional_param_args(sig, eff_args.size > n ? eff_args[0, n] : eff_args)
        pomitted = positional_omitted_params(sig, eff_omitted)
        yval = eff_args.size > n ? eff_args[n]? : nil

        if (expander = @def_body_expander) && node.kind.method_def? && Infer.def_body_needs_expansion?(node)
          scope = if @table.unknown?(c.self_type) && m.owner == Semantics::DefMap::PROGRAM
                    @table.named(Semantics::DefMap::PROGRAM)
                  elsif @table[c.self_type].kind.metaclass?
                    @table[c.self_type].args[0]
                  else
                    c.self_type
                  end
          macro_bindings : Hash(String, TyId)? = nil
          m.bindings.each do |k, v|
            next if @table.unknown?(v) || v == @table.pending
            (macro_bindings ||= {} of String => TyId)[k] = v
          end
          free_var_bindings(c, block_ret).each do |k, v|
            next if @table.unknown?(v) || v == @table.pending
            (macro_bindings ||= {} of String => TyId)[k] = v
          end
          if expanded_src = expander.call(m.site, node, m.owner, scope, macro_bindings)
            expanded_summary = Syntax::Parser.with_tree(expanded_src) do |etree|
              next nil.as(Summaries::Summary?) if etree.has_error?
              enode = etree.root.named_children.first?
              next nil.as(Summaries::Summary?) unless enode && enode.kind.method_def?
              infer_summary_node(enode, etree, ctx, loader, cache, m.site, pargs, pomitted, yval).as(Summaries::Summary?)
            end
            next expanded_summary if expanded_summary
          end
        end

        infer_summary_node(node, node.tree, ctx, loader, cache, m.site, pargs, pomitted, yval)
      end
    end

    private def infer_summary_node(
      node : Syntax::Node,
      tree : Syntax::Tree,
      ctx : DefContext,
      loader : SourceLoader,
      cache : Summaries,
      site : Semantics::Site,
      pargs : Array(TyId),
      pomitted : Set(Int32)?,
      yval : TyId?,
    ) : Summaries::Summary
      inner = Infer.new(HIR::LowerBody.lower(node), ctx, @table)
      inner.source_loader = loader
      inner.summaries = cache
      inner.summary_depth = summary_depth
      inner.summarising = true
      inner.current_def = site
      inner.param_args = pargs
      inner.omitted_params = pomitted
      inner.yield_value = yval
      inner.macro_expander = @macro_expander
      inner.def_body_expander = @def_body_expander
      inner.file = site.file
      inner.with_tree(tree).run
      yields = inner.yield_types.map { |ts| union_or_unknown(ts) }
      Summaries::Summary.new(inner.opaque_macros? ? @table.unknown : inner.return_type, yields, inner.with_self)
    end

    # True when a `method_def` body (or its `rescue`/`else`/`ensure` clauses)
    # contains inline macro syntax that `HIR::LowerBody` cannot lower directly
    # (`{% begin %}`, `{{ }}`, `{% for %}`, `{% %}`, `{% verbatim %}`, or
    # non-`flag?` / non-plain `{% if %}`/`{% unless %}`).
    def self.def_body_needs_expansion?(node : Syntax::Node) : Bool
      return false unless node.kind.method_def?
      body = node.field(Syntax::Field::Body)
      rescues = node.fields(Syntax::Field::Rescue)
      else_n = node.field(Syntax::Field::Else)
      ensure_n = node.field(Syntax::Field::Ensure)

      # Fast byte scan before walking CST: 95%+ of defs contain no macro tags.
      start_b = body ? body.start_byte : (rescues.first?.try(&.start_byte) || else_n.try(&.start_byte) || ensure_n.try(&.start_byte))
      return false unless start_b
      slice = node.tree.text.byte_slice(start_b, node.end_byte - start_b)
      return false unless slice.includes?("{%") || slice.includes?("{{")

      found = false
      check = ->(region : Syntax::Node) do
        return if found
        region.walk do |m|
          next false if found || m.kind.method_def? || m.kind.macro_def?
          case m.kind
          when .macro_begin?, .macro_expression?, .macro_for?, .macro_statement?, .macro_verbatim?, .macro_var?
            found = true
            next false
          when .macro_if?, .macro_unless?
            unless plain_flag_macro_if?(m)
              found = true
            end
            next false
          end
          true
        end
      end

      check.call(body) if body
      rescues.each { |r| check.call(r) if r.named? }
      check.call(else_n) if else_n
      check.call(ensure_n) if ensure_n
      found
    end

    # True when every branch in a `{% if/unless/elsif/else %}` chain has a pure
    # `flag?` condition and a plain Crystal body parseable by `Tree#macro_branch`.
    private def self.plain_flag_macro_if?(node : Syntax::Node) : Bool
      cur = node.as(Syntax::Node?)
      while n = cur
        cond_node = n.field(Syntax::Field::Cond)
        return false unless cond_node && !Items::Cond.parse(cond_node).has_unknown?
        if th = n.field(Syntax::Field::Then)
          return false unless plain_branch_body?(th)
        end
        alt = n.field(Syntax::Field::Else)
        if alt && alt.kind.macro_elsif?
          cur = alt
        else
          if alt && (b = alt.field(Syntax::Field::Body))
            return false unless plain_branch_body?(b)
          end
          cur = nil
        end
      end
      true
    end

    private def self.plain_branch_body?(body : Syntax::Node) : Bool
      kids = body.named_children
      return true if kids.empty?
      return false unless kids.all?(&.kind.macro_content?)
      !body.tree.macro_branch(body).nil?
    end

    # Types of a candidate's `*splat` (Tuple of its arguments) and
    # `**double_splat` (NamedTuple of the extra named arguments) params.
    private def splat_param_types(c : CallCandidate, sig : Items::Signature) : Hash(Int32, TyId)
      result = {} of Int32 => TyId
      return result unless c.structural.compatible?
      sig.params.each_with_index do |p, pi|
        next unless p.name
        case p.kind
        when .splat?
          elems = c.arg_params.each_with_index.select { |(x, _)| x == pi }.map { |(_, i)| c.arg_types[i] }.to_a
          result[pi] = @table.tuple(elems)
        when .double_splat?
          names = [] of String
          types = [] of TyId
          site_named = c.named_params
          site_named.each_with_index do |x, i|
            next unless x == pi
            names << (c.named_names[i]? || "?")
            types << c.arg_types[c.arg_params.size + i]
          end
          result[pi] = @table.named_tuple(names, types)
        end
      end
      result
    end

    # Adds the type param names mentioned in *t* to *names*.
    private def param_names(t : TyId, names : Array(String), depth = 0) : Nil
      return if depth > 8
      ty = @table[t]
      if ty.kind.type_param?
        names << ty.param.not_nil! unless names.includes?(ty.param.not_nil!)
      else
        ty.args.each { |a| param_names(a, names, depth + 1) }
      end
    end

    # Signature-indexed args → order of param bindings in the body (block
    # params are bindings too; `*`/`**` markers without names are not).
    private def positional_param_args(sig : Items::Signature?, args : Array(TyId)) : Array(TyId)
      return [] of TyId unless sig
      result = [] of TyId
      sig.params.each_with_index do |p, i|
        next if p.name.nil? # bare `*` / `&`
        result << (args[i]? || @table.unknown)
      end
      result
    end

    # Signature-indexed omitted param positions → binding-order param indices.
    private def positional_omitted_params(sig : Items::Signature?, omitted : Array(Int32)?) : Set(Int32)?
      return nil unless sig && omitted && !omitted.empty?
      result = Set(Int32).new
      bi = 0
      sig.params.each_with_index do |p, i|
        next if p.name.nil? # bare `*` / `&`
        result << bi if omitted.includes?(i)
        bi += 1
      end
      result.empty? ? nil : result
    end

    # Joined types of each `yield` argument in the candidate's body, with
    # the receiver's generic bindings.
    private def yield_summary(m : MethodMatch, receiver_type : TyId, c : CallCandidate? = nil, block_ret : TyId? = nil) : Array(TyId)
      return [] of TyId if summary_depth <= 0
      cand = c || return [] of TyId
      summary(cand, block_ret, for_yields: true).yields.map do |t|
        r = Subst.apply(@table, t, m.bindings)
        still_open?(r) ? @table.unknown : r
      end
    end

    # Number of parameters the call's block takes, from the candidates'
    # yield summaries. A body with `yield *args` has no textual arity
    # (`Typing#block_param_names` returns nil for it), but its summary
    # knows the count. Nil when no candidate yields or they disagree.
    def block_arity(res : CallResolution) : Int32?
      sizes = Set(Int32).new
      res.candidates.each do |c|
        ts = yield_summary(c.match, c.self_type, c)
        next if ts.empty?
        # A splat over an unknown tuple is one unknown yield: no count.
        return nil if ts.size == 1 && @table.unknown?(ts[0])
        sizes << ts.size
      end
      sizes.size == 1 ? sizes.first : nil
    end

    # Return type of `recv.name(args)` (used by op-assign).
    private def call_return(recv : TyId, name : String, args : Array(TyId), block_ret : TyId?) : TyId?
      return nil if @table.unknown?(recv)
      site = CallSite.new(args.map { |a| CallArg.new(a) }, [] of {String, CallArg}, false, false)
      res = resolver.resolve(method_groups(recv, name), site)
      if b = builtin_return(res, recv, name, args)
        return b
      end
      t = return_type_of(res, block_ret)
      @table.unknown?(t) ? nil : t
    end

    # Type from the built-in rules (number operators, `Proc#call`) when
    # the call has no candidate from source. Compiler
    # facts (the stdlib export) give these methods as candidates with no
    # body and often no return type: the rules still type them (`1 + x`
    # with `x` unknown is Int32, not the union of every overload's
    # return).
    private def builtin_return(res : CallResolution, recv : TyId, name : String, args : Array(TyId)) : TyId?
      return nil unless res.candidates.all? { |c| c.match.site.item.origin.compiler? || c.match.site.item.origin.macro? }
      primitive_op(recv, name, args) || generated_method(recv, name, args)
    end

    private def element_type(t : TyId) : TyId
      ty = @table[t]
      ty.kind.named? && ty.args.size == 1 ? ty.args[0] : @table.unknown
    end

    private def parse_type(text : String, e : HIR::Expr? = nil) : TyId
      TypeExprParser.parse(text, @table, lookup_ns, @ctx.type_params, @ctx.self_type, typeofs: typeof_map(e))
    end

    # `typeof(...)` slices of *e*'s type text to their instance types
    # (`typeof` value exprs are metaclasses), keyed by source text.
    private def typeof_map(e : HIR::Expr?) : Hash(String, TyId)?
      src = @source || return nil
      ofs = e.try(&.type_ofs) || return nil
      return nil if ofs.empty?
      map = {} of String => TyId
      ofs.each do |t|
        r = @body.expr(t).range
        map[src.byte_slice(r.start, r.size)] = instance_of(operand(t))
      end
      map
    end
  end
end
