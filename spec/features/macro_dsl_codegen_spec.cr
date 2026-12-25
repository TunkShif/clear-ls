require "../support/feature_client"
require "../support/prelude"

# Whitebox static-engine tests (compiler worker OFF) for AST-rewriting,
# code-generating, and nested DSL macro patterns.
# Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite) and
# sol-vin/lapis (https://github.com/sol-vin/lapis), MIT.

private def macro_app(src : String, name : String = "macro_dsl") : Hash(String, String)
  {
    "shard.yml"  => "name: #{name}\ntargets:\n  #{name}:\n    main: src/app.cr\n",
    "src/app.cr" => src,
  }
end

private def complete_labels(c : FeatureClient, uri : String, text : String, needle : String, shift = 0) : Array(String)
  c.request("textDocument/completion", {
    textDocument: {uri: uri},
    position:     text_pos(text, text.index!(needle) + shift),
  })["items"].as_a.map(&.["label"].as_s)
end

describe "AST-rewriting and nested DSL macros (pure static engine)" do
  it "expands transition-table define_fsm with enum State and bang transitions" do
    src = <<-CR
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
              State::{{pair[2].id.camelcase}}
            end
          {% end %}
        end
      end

      define_fsm(BuildTask, [
        {:idle, :parse, :analyzing},
        {:analyzing, :link, :done},
      ])

      def use_fsm
        task = BuildTask.new(BuildTask::State::Idle)
        nxt = task.parse!
        task.
      end
      CR
    with_client(macro_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      u = c.open("src/app.cr")
      c.hover!("src/app.cr", "nxt = task.parse!").should contain("nxt : BuildTask::State")
      labels = complete_labels(c, u, src, "task.\n", 5)
      labels.should contain("parse!")
      labels.should contain("link!")
      labels.should contain("state")
    end
  end

  it "expands Def-rewriting memoize decorator macros" do
    src = <<-CR
      module Memoizable
        macro memoize(method_def)
          {% unless method_def.is_a?(Def) %}
            {% raise "memoize expects a def" %}
          {% end %}
          {%
            mname = method_def.name.id
            ret_type = method_def.return_type
          %}
          getter {{mname}}_hits : Int32 = 0
          getter {{mname}}_misses : Int32 = 0

          def {{mname}}({{method_def.args.splat}}) : {{ret_type}}
            {{method_def.body}}
          end
        end
      end

      class Counter
        include Memoizable

        memoize def compute(n : Int32) : Int64
          n.to_i64
        end
      end

      def use_memo
        calc = Counter.new
        res = calc.compute(4)
        hits = calc.compute_hits
        calc.
      end
      CR
    with_client(macro_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      u = c.open("src/app.cr")
      c.hover!("src/app.cr", "res = calc.compute").should contain("res : Int64")
      c.hover!("src/app.cr", "hits = calc.compute_hits").should contain("hits : Int32")
      labels = complete_labels(c, u, src, "calc.\n", 5)
      labels.should contain("compute")
      labels.should contain("compute_hits")
      labels.should contain("compute_misses")
    end
  end

  it "expands single-pass AST class rewriter component Name < Base do ... end" do
    src = <<-CR
      class NodeBase
        getter name : String

        def initialize(@name : String = "")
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
          exports = [] of ASTNode
          rest = [] of ASTNode
        %}
        {% for stmt in stmts %}
          {% if stmt.is_a?(Call) && !stmt.receiver && stmt.name.stringify == "export" %}
            {% exports << stmt.args[0] %}
          {% else %}
            {% rest << stmt %}
          {% end %}
        {% end %}

        class {{cls_name}} < {{parent_name}}
          {% for exp in exports %}
            {% if exp.is_a?(TypeDeclaration) %}
              property {{exp.var.id}} : {{exp.type}} = {{exp.value}}
            {% end %}
          {% end %}
          {% for stmt in rest %}
            {{stmt}}
          {% end %}
        end
      end

      component SensorNode < NodeBase do
        export rate_hz : Float64 = 10.0

        def period : Float64
          1.0
        end
      end

      def use_component
        node = SensorNode.new("s1")
        rate = node.rate_hz
        per = node.period
        node.
      end
      CR
    with_client(macro_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      u = c.open("src/app.cr")
      c.hover!("src/app.cr", "rate = node.rate_hz").should contain("rate : Float64")
      c.hover!("src/app.cr", "per = node.period").should contain("per : Float64")
      labels = complete_labels(c, u, src, "node.\n", 5)
      labels.should contain("rate_hz")
      labels.should contain("period")
      labels.should contain("name")
    end
  end

  it "expands bitfield codec and dimensional operator cross-generation macros" do
    src = <<-CR
      macro def_bitpacket(name, &block)
        {% stmts = block.body.is_a?(Expressions) ? block.body.expressions : [block.body] %}
        {% layout = [] of ASTNode %}
        {% for stmt in stmts %}
          {% if stmt.is_a?(Call) && stmt.name.stringify == "bits" %}
            {% layout << [stmt.args[0], stmt.args[1]] %}
          {% end %}
        {% end %}

        struct {{name}}
          {% for item in layout %}
            {% fname = item[0].id %}
            {% if item[1] == 1 %}
              def {{fname}}? : Bool
                true
              end
              def with_{{fname}}(flag : Bool) : {{name}}
                self
              end
            {% else %}
              def {{fname}} : UInt64
                0_u64
              end
            {% end %}
          {% end %}
        end
      end

      def_bitpacket(PacketHdr) do
        bits :urgent, 1
        bits :channel, 7
      end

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
            end
          {% end %}
          {% for a in units %}
            {% for b in units %}
              {% for c in units %}
                {% if (a[1] - b[1] == c[1]) && (a[2] - b[2] == c[2]) %}
                  struct {{a[0].id}}
                    def /(rhs : {{b[0].id}}) : {{c[0].id}}
                      {{c[0].id}}.new(1.0)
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

      def use_codegen
        hdr = PacketHdr.new.with_urgent(true)
        flag = hdr.urgent?
        chan = hdr.channel
        vel = Metric::Meter.new(10.0) / Metric::Second.new(2.0)
        {flag, chan, vel}
      end
      CR
    with_client(macro_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      c.open("src/app.cr")
      c.hover!("src/app.cr", "hdr = PacketHdr").should contain("hdr : PacketHdr")
      c.hover!("src/app.cr", "flag = hdr.urgent?").should contain("flag : Bool")
      c.hover!("src/app.cr", "chan = hdr.channel").should contain("chan : UInt64")
      c.hover!("src/app.cr", "vel = Metric::Meter").should contain("vel : Metric::Speed")
    end
  end

  it "expands nested signal_bus -> signal, dual-paradigm fsm -> state, onready, and def_table" do
    src = <<-CR
      class TypedChan(*T)
      end

      module BusSignals
        macro signal(decl)
          {% if decl.is_a?(Call) %}
            {% sname = decl.name.id %}
            {% ptypes = decl.args.map(&.type) %}
            def {{sname}} : TypedChan({{ptypes.splat}})
              TypedChan({{ptypes.splat}}).new
            end
          {% end %}
        end
      end

      macro signal_bus(bus_name, &block)
        class {{bus_name.id}}
          include BusSignals
          def self.instance : {{bus_name.id}}
            new
          end
          {{yield}}
        end
      end

      signal_bus AppBus do
        signal job_done(id : Int32, name : String)
      end

      macro state(name, &block)
        private def _enter_{{name.id}} : Nil
        end
      end

      macro fsm(target_or_union, initial, &block)
        {% if target_or_union.is_a?(SymbolLiteral) %}
          getter {{target_or_union.id}} : Symbol = {{initial}}
          getter previous_{{target_or_union.id}} : Symbol? = nil
          {{block.body}}
        {% else %}
          getter state : {{target_or_union}} = {{initial}}
        {% end %}
      end

      struct Idle; end
      struct Busy; end
      alias Phase = Idle | Busy

      class WorkerA
        fsm Phase, initial: Idle.new do
        end
      end

      class WorkerB
        fsm :mode, initial: :scan do
          state :scan do
          end
        end
      end

      class TreeNode
        def resolve(path : String) : TreeNode
          self
        end
      end

      class Meter < TreeNode
        getter reading : Float64 = 1.0
      end

      macro onready(decl)
        {%
          v_name = decl.var.id
          v_type = decl.type
          rhs = decl.value
          path_expr = (rhs.is_a?(Call) && rhs.name.stringify == "~") ? (rhs.receiver ? rhs.receiver : rhs.args[0]) : rhs
        %}
        def {{v_name}} : {{v_type}}
          resolve({{path_expr}}).as({{v_type}})
        end
      end

      class Rig < TreeNode
        onready meter : Meter = ~"meter"
      end

      struct TypedCol(T)
      end

      macro def_table(schema_name, &block)
        {% stmts = block.body.is_a?(Expressions) ? block.body.expressions : [block.body] %}
        {% cols = [] of ASTNode %}
        {% for stmt in stmts %}
          {% if stmt.is_a?(Call) && stmt.name.stringify == "col" && stmt.args[0].is_a?(TypeDeclaration) %}
            {% cols << stmt.args[0] %}
          {% end %}
        {% end %}
        module {{schema_name}}
          {% for c in cols %}
            def self.{{c.var.id}} : TypedCol({{c.type}})
              TypedCol({{c.type}}).new
            end
          {% end %}
        end
      end

      def_table Items do
        col title : String
        col score : Float64
      end

      def use_nested
        bus = AppBus.instance
        chan = bus.job_done
        pa = WorkerA.new.state
        mb = WorkerB.new.mode
        pb = WorkerB.new.previous_mode
        mval = Rig.new.meter.reading
        scol = Items.score
        {chan, pa, mb, pb, mval, scol}
      end
      CR
    with_client(macro_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      c.open("src/app.cr")
      c.hover!("src/app.cr", "chan = bus.job_done").should contain("chan : TypedChan(Int32, String)")
      c.hover!("src/app.cr", "pa = WorkerA").should contain("pa : Phase")
      c.hover!("src/app.cr", "mb = WorkerB").should contain("mb : Symbol")
      c.hover!("src/app.cr", "pb = WorkerB").should contain("pb : Symbol?")
      c.hover!("src/app.cr", "mval = Rig").should contain("mval : Float64")
      c.hover!("src/app.cr", "scol = Items").should contain("scol : TypedCol(Float64)")
    end
  end

  it "keeps hygienic %temp variables isolated from outer locals" do
    src = <<-CR
      macro scoped_add(seed, *terms)
        %acc = {{seed}}
        {% for term in terms %}
          %acc = %acc + {{term}}
        {% end %}
        %acc
      end

      def use_hygiene
        acc = "outer"
        total = scoped_add(1, 2, 3)
        kept = acc
        {total, kept}
      end
      CR
    with_client(macro_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      c.open("src/app.cr")
      c.hover!("src/app.cr", "kept = acc").should contain("kept : String")
    end
  end

  it "expands macro finished over @type.all_subclasses with custom annotations" do
    src = <<-CR
      annotation RpcEndpoint
      end

      abstract class RpcService
        macro finished
          def self.dispatch(name : String) : String
            case name
            {% for svc in @type.all_subclasses %}
              {% for m in svc.methods %}
                {% if ann = m.annotation(RpcEndpoint) %}
                  when {{ann[:name]}}
                    {{svc.name}}.new.{{m.name.id}}
                {% end %}
              {% end %}
            {% end %}
            else
              "404"
            end
          end
        end
      end

      class DemoService < RpcService
        @[RpcEndpoint(name: "ping")]
        def ping : String
          "pong"
        end
      end

      def use_rpc
        out = RpcService.dispatch("ping")
        RpcService.
      end
      CR
    with_client(macro_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      u = c.open("src/app.cr")
      c.hover!("src/app.cr", "out = RpcService.dispatch").should contain("out : String")
      labels = complete_labels(c, u, src, "RpcService.\n", 11)
      labels.should contain("dispatch")
    end
  end

  it "expands escaped macro-in-macro lexical prefix stacks (export_group / finalize)" do
    src = <<-CR
      module InspectorDSL
        macro included
          EVENTS = [] of ASTNode

          macro __push(pfx)
            \\{% EVENTS << [:push, pfx] %}
          end

          macro __pop
            \\{% EVENTS << [:pop] %}
          end

          macro export_group(prefix = "", &block)
            __push(\\{{prefix}})
            \\{{block.body}}
            __pop
          end

          macro export_prop(decl)
            \\{% if decl.is_a?(TypeDeclaration) %}
              \\{% EVENTS << [:prop, decl.var, decl.type, decl.value] %}
            \\{% end %}
          end

          macro finalize_inspector!
            \\{% pfx_stack = [] of String %}
            \\{% fields = [] of ASTNode %}
            \\{% for ev in EVENTS %}
              \\{% if ev[0] == :push %}
                \\{% pfx_stack = pfx_stack + [ev[1]] %}
              \\{% elsif ev[0] == :pop %}
                \\{% next_pfx = [] of String %}
                \\{% for i in (0...(pfx_stack.size - 1)) %}
                  \\{% next_pfx << pfx_stack[i] %}
                \\{% end %}
                \\{% pfx_stack = next_pfx %}
              \\{% elsif ev[0] == :prop %}
                \\{% full_name = "\#{pfx_stack.join("").id}\#{ev[1].id}" %}
                \\{% fields << [full_name, ev[2], ev[3]] %}
              \\{% end %}
            \\{% end %}
            \\{% for f in fields %}
              property \\{{f[0].id}} : \\{{f[1]}} = \\{{f[2]}}
            \\{% end %}
          end
        end
      end

      class RigSpec
        include InspectorDSL

        export_group(prefix: "thr_") do
          export_prop thrust : Float64 = 10.0

          export_group(prefix: "ab_") do
            export_prop boost : Float64 = 1.5
          end
        end

        finalize_inspector!
      end

      def use_rig
        rig = RigSpec.new
        t = rig.thr_thrust
        b = rig.thr_ab_boost
        rig.
      end
      CR
    with_client(macro_app(src), PRELUDE_FILES) do |c|
      c.server.index.facts.methods.should be_empty
      u = c.open("src/app.cr")
      c.hover!("src/app.cr", "t = rig.thr_thrust").should contain("t : Float64")
      c.hover!("src/app.cr", "b = rig.thr_ab_boost").should contain("b : Float64")
      labels = complete_labels(c, u, src, "rig.\n", 4)
      labels.should contain("thr_thrust")
      labels.should contain("thr_ab_boost")
    end
  end
end
