require "./expr"

module ClearLS::HIR
  # Lowered body of one `def` (or other executable item).
  #
  # Arena-based: `exprs`, `bindings`, `scopes` are indexed by their IDs.
  # The source map goes both ways: expression/binding → range is stored on
  # the node; range → node uses the sorted span index (`#expr_at`).
  class Body
    EMPTY_BINDINGS = [] of BindingId

    getter range : TextRange
    getter root : ExprId
    getter exprs : Array(Expr)
    getter bindings : Array(Binding)
    getter scopes : Array(Scope)
    getter param_defaults : Array(ParamDefault)
    @spans : Array({TextRange, ExprId})? = nil
    @exprs_by_range : Hash(TextRange, Array(ExprId))? = nil
    @block_args_by_scope : Hash(ScopeId, Array(BindingId))? = nil
    @type_decls : Hash(BindingId, ExprId)? = nil
    @first_assigns : Hash(BindingId, ExprId)? = nil
    @assign_targets : Set(ExprId)? = nil

    def initialize(@range, @root, @exprs, @bindings, @scopes, @param_defaults = [] of ParamDefault)
    end

    def expr(id : ExprId) : Expr
      @exprs[id.value]
    end

    def binding(id : BindingId) : Binding
      @bindings[id.value]
    end

    def scope(id : ScopeId) : Scope
      @scopes[id.value]
    end

    # Expressions whose exact source span equals *range* (in arena order).
    def exprs_at_range(range : TextRange) : Array(ExprId)?
      index = @exprs_by_range ||= begin
        h = {} of TextRange => Array(ExprId)
        @exprs.each { |e| (h[e.range] ||= [] of ExprId) << e.id }
        h
      end
      index[range]?
    end

    # First expression with exact *range* matching the block (O(1) range lookup).
    def find_expr(range : TextRange, & : Expr -> Bool) : Expr?
      ids = exprs_at_range(range) || return nil
      ids.each do |id|
        e = expr(id)
        return e if yield e
      end
      nil
    end

    # Block/proc argument bindings (`BindingKind::BlockArg`) belonging to
    # *scope*, in declaration order (preserves duplicate `_` params).
    def block_args(scope : ScopeId) : Array(BindingId)
      index = @block_args_by_scope ||= begin
        h = {} of ScopeId => Array(BindingId)
        @bindings.each do |b|
          (h[b.scope] ||= [] of BindingId) << b.id if b.kind.block_arg?
        end
        h
      end
      index[scope]? || EMPTY_BINDINGS
    end

    # First `TypeDecl` expression declaring *binding*, if any (O(1) lookup).
    def type_decl_expr(binding : BindingId) : Expr?
      index = @type_decls ||= begin
        h = {} of BindingId => ExprId
        @exprs.each do |e|
          if e.kind.type_decl? && (b = e.binding)
            h[b] ||= e.id
          end
        end
        h
      end
      index[binding]?.try { |id| expr(id) }
    end

    # First `Assign` or `TypeDecl` expression whose first child targets
    # *binding* (O(1) lookup).
    def first_assign_expr(binding : BindingId) : Expr?
      index = @first_assigns ||= begin
        h = {} of BindingId => ExprId
        @exprs.each do |e|
          next unless e.kind.assign? || e.kind.type_decl?
          if (first = e.children.first?) && (b = expr(first).binding)
            h[b] ||= e.id
          end
        end
        h
      end
      index[binding]?.try { |id| expr(id) }
    end

    # True when *id* is the LHS target child of an `Assign` or `TypeDecl`.
    def assign_target?(id : ExprId) : Bool
      targets = @assign_targets ||= begin
        s = Set(ExprId).new
        @exprs.each do |e|
          if (e.kind.assign? || e.kind.type_decl?) && (first = e.children.first?)
            s << first
          end
        end
        s
      end
      targets.includes?(id)
    end

    # Innermost scope containing *offset*.
    def scope_at(offset : UInt32) : ScopeId
      best = ScopeId.new(0)
      best_size = UInt32::MAX
      @scopes.each do |s|
        if s.range.touches?(offset) && s.range.size <= best_size
          best, best_size = s.id, s.range.size
        end
      end
      best
    end

    # Bindings visible at *offset*: the scope chain at that point, filtered
    # to bindings whose declaring name ends at or before *offset* (Crystal
    # locals are positional). Inner bindings shadow outer ones of the same
    # name.
    def visible_bindings(offset : UInt32) : Array(Binding)
      seen = Set(String).new
      result = [] of Binding
      sid = scope_at(offset).as(ScopeId?)
      while id = sid
        s = scope(id)
        s.bindings.each_value do |bid|
          b = binding(bid)
          next unless b.name_range.end <= offset
          result << b if seen.add?(b.name)
        end
        sid = s.parent
      end
      result
    end

    # Binding whose declaration or reference covers *offset*.
    def binding_at(offset : UInt32) : {Binding, Reference}?
      @bindings.each do |b|
        b.references.each do |r|
          return {b, r} if r.range.touches?(offset)
        end
      end
      nil
    end

    # Smallest expression covering *offset*.
    def expr_at(offset : UInt32) : Expr?
      spans = @spans ||= @exprs.map { |e| {e.range, e.id} }.sort_by! { |(r, _)| {r.size, r.start} }
      spans.each do |(r, id)|
        return expr(id) if r.touches?(offset)
      end
      nil
    end
  end
end
