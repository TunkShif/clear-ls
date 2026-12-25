# Multi-file usage of nested DSL macros defined in src/dsl.cr.
# Pattern credit: sol-vin/lapis & sol-vin/wavellite (MIT).
require "./dsl"

signal_bus AppEvents do
  signal job_finished(job_id : Int32, label : String)
  signal quota_hit(total : Int32)
end

struct Idle; end
record Running, speed : Float64
alias JobPhase = Idle | Running

class RunnerCtrl
  fsm JobPhase, initial: Idle.new do
  end
end

class ScannerUnit
  fsm :mode, initial: :scan do
    state :scan do
      enter { }
      step { }
    end

    state :active do
      enter { }
      step { }
    end
  end
end

component SensorNode < NodeBase do
  export rate_hz : Float64 = 10.0
  export enabled : Bool = true

  def sample_interval : Float64
    1.0 / @rate_hz
  end
end

class MeterNode < TreeNode
  property reading : Float64 = 0.0
end

class DeviceRig < TreeNode
  onready meter : MeterNode = ~"meter"
end

def_table ItemsTable, "items" do
  col id : Int32
  col title : String
  col score : Float64
end

def exercise_nested_dsl : Nil
  bus = AppEvents.instance
  # ^ hover:AppEvents
  finished_chan = bus.job_finished
  # ^ hover:"TypedChannel(Int32, String)"
  bus.job_finished += ->(jid : Int32, lbl : String) { _ = {jid, lbl}; nil }

  ctrl = RunnerCtrl.new
  ctrl.transition_to(Running.new(2.5))
  phase = ctrl.state
  # ^ hover:JobPhase

  unit = ScannerUnit.new
  cur_mode = unit.mode
  # ^ hover:Symbol
  prev_mode = unit.previous_mode
  # ^ hover:Symbol?

  sensor = SensorNode.new("s1")
  rate = sensor.rate_hz
  # ^ hover:Float64
  interval = sensor.sample_interval
  # ^ hover:Float64

  rig = DeviceRig.new
  rig.add("meter", MeterNode.new)
  meter_ref = rig.meter
  # ^ hover:MeterNode
  meter_val = meter_ref.reading
  # ^ hover:Float64

  row = ItemsTable::Row.new(1, "alpha", 9.5)
  row_title = row.title
  # ^ hover:String
  score_col = ItemsTable.score
  # ^ hover:TypedCol(Float64)
  tname = ItemsTable.table_name
  # ^ hover:String

  # scratch_completion
  _ = {finished_chan, phase, cur_mode, prev_mode, rate, interval, meter_val, row_title, score_col, tname}
end

exercise_nested_dsl
