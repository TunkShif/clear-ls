# Neutralized multi-file nested DSL macro primitives:
# signal_bus -> signal, variadic *T signals with += identity setters,
# dual-paradigm fsm -> state, single-pass AST component class rewriter,
# unary-~ onready lazy lookup, and def_table typed column DSL.
# Pattern credit: sol-vin/lapis (https://github.com/sol-vin/lapis) via
# sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).

# 1. Variadic *T typed signals + signal_bus outer macro
class TypedChannel(*T)
  @subs = [] of Proc(*T, Nil)

  def on(&block : *T -> Nil) : Nil
    @subs << block
  end

  def +(cb : Proc(*T, Nil)) : self
    @subs << cb
    self
  end

  def emit(*args : *T) : Nil
    @subs.each(&.call(*args))
  end
end

module BusSignals
  macro signal(decl)
    {% if decl.is_a?(Call) %}
      {% sname = decl.name.id %}
      {% ptypes = decl.args.map(&.type) %}
      @_sig_{{sname}} : TypedChannel({{ptypes.splat}})? = nil
      def {{sname}} : TypedChannel({{ptypes.splat}})
        @_sig_{{sname}} ||= TypedChannel({{ptypes.splat}}).new
      end

      def {{sname}}=(val : TypedChannel({{ptypes.splat}})) : TypedChannel({{ptypes.splat}})
        val
      end
    {% end %}
  end
end

macro signal_bus(bus_name, &block)
  class {{bus_name.id}}
    include BusSignals

    @@instance : {{bus_name.id}}? = nil

    def self.instance : {{bus_name.id}}
      @@instance ||= new
    end

    {{yield}}
  end
end

# 2. Dual-paradigm FSM macro (Union Struct FSM & Nested Symbol state blocks)
macro state(name, &block)
  {% s_name = name.id %}
  {% enter_body = nil %}
  {% step_body = nil %}
  {% stmts = block.body.is_a?(Expressions) ? block.body.expressions : [block.body] %}
  {% for expr in stmts %}
    {% if expr.is_a?(Call) && expr.block %}
      {% if expr.name.stringify == "enter" %}
        {% enter_body = expr.block.body %}
      {% elsif expr.name.stringify == "step" %}
        {% step_body = expr.block.body %}
      {% end %}
    {% end %}
  {% end %}

  private def _on_enter_{{s_name}} : Nil
    {{enter_body}}
  end

  private def _on_step_{{s_name}}(dt : Float64) : Nil
    {{step_body}}
  end
end

macro fsm(target_or_union, initial, &block)
  {% if target_or_union.is_a?(SymbolLiteral) %}
    {% var_name = target_or_union.id %}
    getter {{var_name}} : Symbol = {{initial}}
    getter previous_{{var_name}} : Symbol? = nil
    {% states = [] of ASTNode %}
    {% if block %}
      {{block.body}}
      {% stmts = block.body.is_a?(Expressions) ? block.body.expressions : [block.body] %}
      {% for expr in stmts %}
        {% if expr.is_a?(Call) && expr.name.stringify == "state" %}
          {% states << expr.args[0] %}
        {% end %}
      {% end %}
    {% end %}

    def transition_to(next_s : Symbol) : Bool
      @previous_{{var_name}} = @{{var_name}}
      @{{var_name}} = next_s
      case next_s
      {% for st in states %}
      when {{st}} then _on_enter_{{st.id}}
      {% end %}
      end
      true
    end

    def update_state(dt : Float64) : Nil
      case @{{var_name}}
      {% for st in states %}
      when {{st}} then _on_step_{{st.id}}(dt)
      {% end %}
      end
    end
  {% else %}
    getter state : {{target_or_union}} = {{initial}}

    def transition_to(new_s : {{target_or_union}}) : Nil
      @state = new_s
    end
  {% end %}
end

# 3. Single-pass AST class rewriter (`component Name < Base do ... end`)
class NodeBase
  getter name : String
  getter tags = [] of String

  def initialize(@name : String = self.class.name)
  end
end

macro component(header, &block)
  {%
    if header.is_a?(Call) && header.name.stringify == "<"
      cls_name = header.receiver
      parent_name = header.args[0]
    else
      cls_name = header
      parent_name = "NodeBase".id
    end
    stmts = block.body.is_a?(Expressions) ? block.body.expressions : [block.body]
    declared_exports = [] of ASTNode
    passthrough = [] of ASTNode
  %}
  {% for stmt in stmts %}
    {% if stmt.is_a?(Call) && !stmt.receiver && stmt.name.stringify == "export" %}
      {% declared_exports << stmt.args[0] %}
    {% else %}
      {% passthrough << stmt %}
    {% end %}
  {% end %}

  class {{cls_name}} < {{parent_name}}
    {% for exp in declared_exports %}
      {% if exp.is_a?(TypeDeclaration) %}
        property {{exp.var.id}} : {{exp.type}} = {{exp.value}}
      {% end %}
    {% end %}

    {% for stmt in passthrough %}
      {{stmt}}
    {% end %}
  end
end

# 4. Lazy `onready` macro unwrapping unary `~"Path"` TypeDeclaration
class TreeNode
  @children = {} of String => TreeNode

  def add(key : String, child : TreeNode) : TreeNode
    @children[key] = child
  end

  def resolve_path(path : String) : TreeNode
    @children[path]
  end
end

macro onready(decl)
  {% unless decl.is_a?(TypeDeclaration) %}
    {% raise "onready expects TypeDeclaration" %}
  {% end %}
  {%
    v_name = decl.var.id
    v_type = decl.type
    rhs = decl.value
    if rhs.is_a?(Call) && rhs.name.stringify == "~"
      path_expr = rhs.receiver ? rhs.receiver : rhs.args[0]
    else
      path_expr = rhs
    end
  %}
  @_lazy_{{v_name}} : {{v_type}}? = nil

  def {{v_name}} : {{v_type}}
    @_lazy_{{v_name}} ||= resolve_path({{path_expr}}).as({{v_type}})
  end
end

# 5. Schema macro generating nested module + Row record + TypedCol(T)
struct TypedCol(T)
  getter table : String
  getter name : String

  def initialize(@table : String, @name : String)
  end

  def full_name : String
    "#{@table}.#{@name}"
  end
end

macro def_table(schema_name, sql_table, &block)
  {% stmts = block.body.is_a?(Expressions) ? block.body.expressions : [block.body] %}
  {% cols = [] of ASTNode %}
  {% for stmt in stmts %}
    {% if stmt.is_a?(Call) && stmt.name.stringify == "col" && stmt.args[0].is_a?(TypeDeclaration) %}
      {% cols << stmt.args[0] %}
    {% end %}
  {% end %}

  module {{schema_name}}
    record Row, {% for c, idx in cols %}{{c.var.id}} : {{c.type}}{% if idx < cols.size - 1 %}, {% end %}{% end %}

    def self.table_name : String
      {{sql_table}}
    end

    {% for c in cols %}
      def self.{{c.var.id}} : TypedCol({{c.type}})
        TypedCol({{c.type}}).new({{sql_table}}, {{c.var.stringify}})
      end
    {% end %}
  end
end
