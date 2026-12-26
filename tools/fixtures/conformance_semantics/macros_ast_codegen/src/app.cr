# AST-inspecting & code-generating macro patterns:
# transition-table FSM, Def-rewriting decorator, bitfield wire-frame generator,
# dimensional algebra operators, annotation reflection, and hygienic %temp vars.
# Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).

# 1. Transition-table enum FSM macro
macro define_fsm(name, transitions)
  class {{name.id}}
    {% states = [] of MacroId %}
    {% for pair in transitions %}
      {% states << pair[0].id unless states.includes?(pair[0].id) %}
      {% states << pair[2].id unless states.includes?(pair[2].id) %}
    {% end %}

    enum State
      {% for st in states %}
        {{st.camelcase}}
      {% end %}
    end

    getter state : State

    def initialize(@state : State)
    end

    {% for pair in transitions %}
      def {{pair[1].id}}! : State
        if @state == State::{{pair[0].id.camelcase}}
          @state = State::{{pair[2].id.camelcase}}
        else
          raise "Invalid transition"
        end
      end
    {% end %}
  end
end

define_fsm(BuildTask, [
  {:idle, :parse, :analyzing},
  {:analyzing, :compile, :linking},
  {:linking, :link, :done},
])

# 2. Method-rewriting decorator macro (`Def` AST inspection)
module Memoizable
  macro memoize(method_def)
    {% unless method_def.is_a?(Def) %}
      {% raise "memoize expects a def" %}
    {% end %}
    {%
      mname = method_def.name.id
      arg_names = method_def.args.map(&.name.id)
      arg_types = method_def.args.map(&.restriction)
      ret_type = method_def.return_type
    %}
    @__cache_{{mname}} = Hash(Tuple({{arg_types.splat}}), {{ret_type}}).new
    getter {{mname}}_hits : Int32 = 0
    getter {{mname}}_misses : Int32 = 0

    private def __raw_{{mname}}({{method_def.args.splat}}) : {{ret_type}}
      {{method_def.body}}
    end

    def {{mname}}({{method_def.args.splat}}) : {{ret_type}}
      %key = { {{arg_names.splat}} }
      if @__cache_{{mname}}.has_key?(%key)
        @{{mname}}_hits += 1
        return @__cache_{{mname}}[%key]
      end
      @{{mname}}_misses += 1
      %val = __raw_{{mname}}({{arg_names.splat}})
      @__cache_{{mname}}[%key] = %val
      %val
    end
  end
end

class PathCounter
  include Memoizable

  memoize def grid_paths(rows : Int32, cols : Int32) : Int64
    return 1_i64 if rows == 0 || cols == 0
    grid_paths(rows - 1, cols) + grid_paths(rows, cols - 1)
  end
end

# 3. Compile-time bitfield codec generator
macro def_bitpacket(name, total_bits, &block)
  {% stmts = block.body.is_a?(Expressions) ? block.body.expressions : [block.body] %}
  {% cursor = 0 %}
  {% layout = [] of ASTNode %}
  {% for stmt in stmts %}
    {% if stmt.is_a?(Call) && stmt.name.stringify == "bits" %}
      {% layout << [stmt.args[0], cursor, stmt.args[1]] %}
      {% cursor = cursor + stmt.args[1] %}
    {% end %}
  {% end %}
  {% if cursor != total_bits %}
    {% raise "bit width mismatch" %}
  {% end %}

  struct {{name}}
    getter raw : UInt32

    def initialize(@raw : UInt32 = 0_u32)
    end

    {% for item in layout %}
      {% fname = item[0].id %}
      {% shift = item[1] %}
      {% width = item[2] %}
      {% mask = (1 << width) - 1 %}
      {% if width == 1 %}
        def {{fname}}? : Bool
          ((@raw >> {{shift}}) & 1_u32) == 1_u32
        end

        def with_{{fname}}(flag : Bool) : {{name}}
          bit = 1_u32 << {{shift}}
          {{name}}.new(flag ? (@raw | bit) : (@raw & ~bit))
        end
      {% else %}
        def {{fname}} : UInt32
          (@raw >> {{shift}}) & {{mask}}_u32
        end

        def with_{{fname}}(val : Int) : {{name}}
          cleared = @raw & ~({{mask}}_u32 << {{shift}})
          {{name}}.new(cleared | ((val.to_u32 & {{mask}}_u32) << {{shift}}))
        end
      {% end %}
    {% end %}

    def self.diagram : String
      "32b"
    end
  end
end

def_bitpacket(FrameHeader, 32) do
  bits :urgent, 1
  bits :version, 3
  bits :channel, 12
  bits :seq_id, 16
end

# 4. Cross-generated dimensional unit operators
macro unit_system(mod_name, &block)
  {% stmts = block.body.is_a?(Expressions) ? block.body.expressions : [block.body] %}
  {% units = [] of ASTNode %}
  {% for stmt in stmts %}
    {% if stmt.is_a?(Call) && stmt.name.stringify == "unit" %}
      {% units << [stmt.args[0], stmt.args[1][0], stmt.args[1][1]] %}
    {% end %}
  {% end %}

  module {{mod_name}}
    {% for u in units %}
      struct {{u[0].id}}
        getter value : Float64
        def initialize(@value : Float64); end
        def +(other : {{u[0].id}}) : {{u[0].id}}; {{u[0].id}}.new(@value + other.value); end
      end
    {% end %}

    {% for a in units %}
      {% for b in units %}
        {% for c in units %}
          {% if (a[1] + b[1] == c[1]) && (a[2] + b[2] == c[2]) %}
            struct {{a[0].id}}
              def *(rhs : {{b[0].id}}) : {{c[0].id}}
                {{c[0].id}}.new(@value * rhs.value)
              end
            end
          {% end %}
          {% if (a[1] - b[1] == c[1]) && (a[2] - b[2] == c[2]) %}
            struct {{a[0].id}}
              def /(rhs : {{b[0].id}}) : {{c[0].id}}
                {{c[0].id}}.new(@value / rhs.value)
              end
            end
          {% end %}
        {% end %}
      {% end %}
    {% end %}
  end
end

unit_system Metric do
  unit Meter,  {1, 0}
  unit Second, {0, 1}
  unit Speed,  {1, -1}
end

# 5. Custom @[Annotation] + @type.instance_vars reflection
annotation FieldMeta
end

module SchemaInspect
  macro included
    def self.schema_name : String
      {{ @type.name.stringify }}
    end
  end

  def schema_fields : Array(String)
    {% begin %}
      [
        {% for ivar in @type.instance_vars %}
          {{ ivar.name.stringify }},
        {% end %}
      ] of String
    {% end %}
  end
end

struct Profile
  include SchemaInspect

  @[FieldMeta(label: "Title")]
  getter title : String

  @[FieldMeta(label: "Rank")]
  getter rank : Int32

  def initialize(@title : String, @rank : Int32)
  end
end

# 6. Hygienic %acc gensym (must not clobber outer local `acc : String`)
macro scoped_sum(seed, *terms)
  %acc = {{seed}}
  {% for term in terms %}
    %acc += {{term}}
  {% end %}
  %acc
end

def run_codegen_demo : Nil
  task = BuildTask.new(:idle)
  next_state = task.parse!
  # ^ hover:BuildTask::State

  calc = PathCounter.new
  total_paths = calc.grid_paths(4, 4)
  # ^ hover:Int64
  cache_hits = calc.grid_paths_hits
  # ^ hover:Int32

  header = FrameHeader.new.with_urgent(true).with_channel(7)
  # ^ hover:FrameHeader
  is_urgent = header.urgent?
  # ^ hover:Bool
  chan_num = header.channel
  # ^ hover:UInt32
  diag_str = FrameHeader.diagram
  # ^ hover:String

  dist = Metric::Meter.new(40.0)
  span = Metric::Second.new(8.0)
  vel = dist / span
  # ^ hover:Metric::Speed
  back = vel * span
  # ^ hover:Metric::Meter

  prof = Profile.new("demo", 1)
  sname = Profile.schema_name
  # ^ hover:String
  sfields = prof.schema_fields
  # ^ hover:Array(String)

  acc = "keep_string"
  summed = scoped_sum(10, 20, 30)
  # ^ hover:Int32
  kept_acc = acc
  # ^ hover:String

  # scratch_completion
  _ = {next_state, total_paths, cache_hits, is_urgent, chan_num, diag_str, back, sname, sfields, summed, kept_acc}
end

run_codegen_demo

module PrimaryKeyQueryable(T)
  macro included
    def self.find(id) : T
      new.find(id)
    end

    def find(id) : T
      T.new
    end
  end
end

class Account
  def nickname : String
    "alice"
  end
end

class AccountQuery
  include PrimaryKeyQueryable(Account)
end

module Assignable
  macro needs(decl)
    getter {{ decl.var }}
    {% ASSIGNS << decl %}
  end
end

abstract class BaseLayout
  include Assignable
  ASSIGNS = [] of Nil
  needs current_user : String?
end

class DetailPage < BaseLayout
  ASSIGNS = [] of Nil
  needs title : String

  def initialize(@current_user : String? = nil, @title : String = "")
  end

  def render : Tuple(String?, String)
    me = current_user
    # ^ hover:String?
    title_up = title.upcase
    # ^ hover:String
    {me, title_up}
  end
end

def run_macro_generics_and_accessors : Nil
  acct = AccountQuery.find(1)
  # ^ hover:Account
  nick = acct.nickname
  # ^ hover:String
  page = DetailPage.new("u", "hi")
  rendered = page.render
  _ = {nick, rendered}
end

run_macro_generics_and_accessors

# 7. Annotation node passed directly as a macro call argument (Marten field pattern)
annotation FieldSpec
end

module ModelFieldMacro
  macro contribute_field(model_klass, field_id, field_ann, kwargs)
    class ::{{model_klass}}
      @{{field_id}} : {{field_ann[:exposed_type]}}?

      def {{field_id}} : {{field_ann[:exposed_type]}}?
        @{{field_id}}
      end

      def {{field_id}}! : {{field_ann[:exposed_type]}}
        @{{field_id}}.not_nil!
      end
    end
  end
end

class PlayerRecord
  ModelFieldMacro.contribute_field(
    PlayerRecord,
    player_id,
    @[FieldSpec(id: :big_int, exposed_type: Int64)],
    {primary_key: true}
  )
end

def run_annotation_arg_macro : Nil
  rec = PlayerRecord.new
  opt_id = rec.player_id
  # ^ hover:Int64?
  req_id = rec.player_id!
  # ^ hover:Int64
  _ = {opt_id, req_id}
end

run_annotation_arg_macro
