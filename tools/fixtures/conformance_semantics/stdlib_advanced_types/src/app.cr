# Neutralized advanced Crystal types, stdlib macros, concurrency, and
# serialization idioms.
# Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).
require "json"
require "yaml"

# 1. Algebraic generic Result-style struct with `forall U`
struct Outcome(T, E)
  private getter payload : T | E
  getter? ok : Bool

  private def initialize(@payload : T | E, @ok : Bool)
  end

  def self.ok(val : T) : self
    new(val, true)
  end

  def self.err(err : E) : self
    new(err, false)
  end

  def map(& : T -> U) : Outcome(U, E) forall U
    if @ok
      Outcome(U, E).ok(yield @payload.as(T))
    else
      Outcome(U, E).err(@payload.as(E))
    end
  end

  def unwrap_or(fallback : T) : T
    @ok ? @payload.as(T) : fallback
  end
end

# 2. Generic Enumerable({K, V}) container
class BoundedCache(K, V)
  include Enumerable({K, V})

  def initialize(@capacity : Int32)
    @entries = Hash(K, V).new
  end

  def []=(key : K, val : V) : V
    @entries.delete(key)
    @entries[key] = val
    @entries.shift if @entries.size > @capacity
    val
  end

  def each(& : {K, V} ->) : Nil
    @entries.each { |k, v| yield({k, v}) }
  end
end

# 3. Bitwise @[Flags] enum + exhaustive `case ... in`
@[Flags]
enum AccessPerm : UInt8
  Read
  Write
  Exec
end

enum RunMode
  Fast
  Safe
end

def describe_mode(mode : RunMode) : String
  case mode
  in .fast? then "fast"
  in .safe? then "safe"
  end
end

# 4. Recursive type alias + exhaustive narrowing
alias CalcNode = Int32 | Tuple(Symbol, Array(CalcNode))

def eval_calc(node : CalcNode) : Int32
  case node
  in Int32
    node
  in Tuple(Symbol, Array(CalcNode))
    op, children = node
    vals = children.map { |sub| eval_calc(sub) }
    op == :add ? vals.sum : vals.product
  end
end

# 5. Synthesized equality/cloning, delegation, and `previous_def` reopening
class ServiceTarget
  property host : String
  property port : Int32

  def initialize(@host : String, @port : Int32)
  end

  def_equals_and_hash @host, @port
  def_clone
end

class WorkQueue
  @items = [] of String

  delegate size, empty?, first?, to: @items

  def enqueue(entry : String) : self
    @items << entry.strip
    self
  end
end

class WorkQueue
  getter total_added : Int32 = 0

  def enqueue(entry : String) : self
    @total_added += 1
    previous_def("[#{@total_added}] #{entry}")
  end
end

# 6. Phantom unit generic structs + metatype (T.class) overloads
module Dim
  struct Meters; end
  struct Seconds; end
  struct Rate; end
end

struct Measure(U)
  getter raw : Float64

  def initialize(@raw : Float64)
  end

  def +(other : Measure(U)) : Measure(U)
    Measure(U).new(@raw + other.raw)
  end
end

def compute_rate(dist : Measure(Dim::Meters), span : Measure(Dim::Seconds)) : Measure(Dim::Rate)
  Measure(Dim::Rate).new(dist.raw / span.raw)
end

def zero_for(kind : Int32.class) : Int32
  0
end

def zero_for(kind : String.class) : String
  ""
end

# 7. Dual JSON::Serializable + YAML::Serializable struct
struct ServiceManifest
  include JSON::Serializable
  include YAML::Serializable

  getter service_name : String

  @[JSON::Field(key: "maxRetries")]
  @[YAML::Field(key: "max_retries")]
  getter max_retries : Int32
end

def exercise_all : Nil
  parsed = Outcome(Int32, String).ok(8080)
  mapped = parsed.map { |port| "http://127.0.0.1:#{port}" }
  # ^ hover:"Outcome(String, String)"
  unwrapped = mapped.unwrap_or("fallback")
  # ^ hover:String

  cache = BoundedCache(String, Int32).new(4)
  cache["alpha"] = 1
  pairs = cache.to_a
  # ^ hover:"Array(Tuple(String, Int32))"

  perms = AccessPerm::Read | AccessPerm::Exec
  # ^ hover:AccessPerm
  can_read = perms.read?
  # ^ hover:Bool
  mode_label = describe_mode(RunMode::Fast)
  # ^ hover:String

  expr_tree : CalcNode = {:add, [2, 3] of CalcNode}
  calc_sum = eval_calc(expr_tree)
  # ^ hover:Int32

  target = ServiceTarget.new("127.0.0.1", 9000)
  cloned = target.clone
  # ^ hover:ServiceTarget

  queue = WorkQueue.new.enqueue("job-a")
  q_size = queue.size
  # ^ hover:Int32
  q_head = queue.first?
  # ^ hover:String?
  q_total = queue.total_added
  # ^ hover:Int32

  dist = Measure(Dim::Meters).new(100.0) + Measure(Dim::Meters).new(20.0)
  # ^ hover:"Measure(Dim::Meters)"
  rate = compute_rate(dist, Measure(Dim::Seconds).new(10.0))
  # ^ hover:"Measure(Dim::Rate)"
  zero_num = zero_for(Int32)
  # ^ hover:Int32
  zero_str = zero_for(String)
  # ^ hover:String

  chan_a = Channel(String).new(2)
  chan_b = Channel(Int32).new(2)
  chan_a.send("ready")
  selected = select
  when msg = chan_a.receive
    msg
  when num = chan_b.receive
    num.to_s
  end
  selected_val = selected
  # ^ hover:String

  manifest = ServiceManifest.from_json(%({"service_name":"api","maxRetries":3}))
  # ^ hover:ServiceManifest
  pretty = manifest.to_pretty_json
  # ^ hover:String
  from_yml = ServiceManifest.from_yaml("service_name: api\nmax_retries: 3\n")
  # ^ hover:ServiceManifest

  # scratch_completion
  _ = {unwrapped, pairs, can_read, mode_label, calc_sum, cloned, q_size, q_head, q_total, rate, zero_num, zero_str, selected, pretty, from_yml}
end

exercise_all
