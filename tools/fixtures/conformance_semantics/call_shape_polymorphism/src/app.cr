# Per-call-shape polymorphic type inference: unannotated Crystal defs
# specialized by argument types at each call site (basic to complex).

# 1. Basic: single unannotated polymorphic def called with distinct types
def combine(lhs, rhs)
  lhs + rhs
end

# 2. Duck-typed structural dispatch across unrelated classes
class TextPacket
  def payload
    "hello"
  end
end

class NumPacket
  def payload
    42
  end
end

def unwrap_payload(pkt)
  pkt.payload
end

# 3. Multi-hop transitive call chain
def duplicate(val)
  combine(val, val)
end

def tag_pair(key, val)
  {key, duplicate(val)}
end

# 4. Call-shape branch pruning via `is_a?`
def measure_or_double(val)
  if val.is_a?(String)
    val.size
  else
    val * 2
  end
end

# 5. Polymorphic `yield` and `with ... yield` specialization
def transform_with(val, &)
  yield val
end

def run_scoped(target, &)
  with target yield
end

# 6. Direct and mutual recursion preserving call-site types
def repeat_combine(val, count : Int32)
  return val if count <= 1
  combine(val, repeat_combine(val, count - 1))
end

def even_step(val, steps : Int32)
  return val if steps <= 0
  odd_step(val, steps - 1)
end

def odd_step(val, steps : Int32)
  return val if steps <= 0
  even_step(val, steps - 1)
end

# 7. Unannotated generic container method + polymorphic default argument
class Holder(T)
  getter inner : T

  def initialize(@inner : T)
  end

  def map_inner(&)
    Holder.new(yield @inner)
  end
end

def fallback_or(primary, backup = "none")
  primary || backup
end

def exercise_call_shapes(maybe_str : String?) : Nil
  # 1. Basic polymorphic `combine`
  sum_int = combine(1, 2)
  # ^ hover:Int32
  sum_flt = combine(1.5, 2.5)
  # ^ hover:Float64
  sum_str = combine("foo", "bar")
  # ^ hover:String
  sum_arr = combine([1], [2])
  # ^ hover:Array(Int32)

  # 2. Duck-typed structural dispatch
  txt_out = unwrap_payload(TextPacket.new)
  # ^ hover:String
  num_out = unwrap_payload(NumPacket.new)
  # ^ hover:Int32

  # 3. Multi-hop transitive specialization
  tagged_str = tag_pair(:msg, "hi")
  # ^ hover:"Tuple(Symbol, String)"
  tagged_num = tag_pair("id", 7)
  # ^ hover:"Tuple(String, Int32)"

  # 4. Dead-branch elimination per call shape
  from_str = measure_or_double("abc")
  # ^ hover:Int32
  from_flt = measure_or_double(2.5)
  # ^ hover:Float64

  # 5. Polymorphic `yield` and `with ... yield`
  mapped_len = transform_with("crystal") { |item| item.size }
  # ^ hover:Int32
  #                                         ^ hover:String
  mapped_str = transform_with(42) { |item| item.to_s }
  # ^ hover:String
  #                                  ^ hover:Int32
  scoped_txt = run_scoped(TextPacket.new) { payload }
  # ^ hover:String
  scoped_num = run_scoped(NumPacket.new) { payload }
  # ^ hover:Int32

  # 6. Direct and mutual recursion
  rec_str = repeat_combine("ab", 3)
  # ^ hover:String
  rec_int = repeat_combine(5, 3)
  # ^ hover:Int32
  mut_str = even_step("ok", 4)
  # ^ hover:String
  mut_arr = even_step([1, 2], 4)
  # ^ hover:Array(Int32)

  # 7. Unannotated generic container transform + polymorphic default arg
  held_str = Holder.new(10).map_inner { |val| val.to_s }
  # ^ hover:Holder(String)
  held_len = held_str.map_inner { |val| val.size }
  # ^ hover:Holder(Int32)

  fb_default = fallback_or(nil)
  # ^ hover:String
  fb_custom = fallback_or(nil, 99)
  # ^ hover:Int32
  fb_union = fallback_or(maybe_str, 0)
  # ^ hover:"Int32 | String"

  # scratch_edit
  _ = {
    sum_int, sum_flt, sum_str, sum_arr,
    txt_out, num_out,
    tagged_str, tagged_num,
    from_str, from_flt,
    mapped_len, mapped_str, scoped_txt, scoped_num,
    rec_str, rec_int, mut_str, mut_arr,
    held_len, fb_default, fb_custom, fb_union,
  }
end

exercise_call_shapes("ready")

class CommentRoute
  def self.with(
    id,
    # optional params
    node = nil,
    anchor : String? = nil,
  ) : String
    "/#{id}/#{node}/#{anchor}"
  end
end

class OrderQuerySet(M)
  include Enumerable(M)

  def each(&)
    yield M.new
  end

  def order(*fields : String | Symbol)
    order(fields.to_a)
  end

  def order(fields : Array(String | Symbol))
    self
  end
end

class OrderPlayer
  def name : String
    "p"
  end
end

def exercise_splats_and_comments : Nil
  route_path = CommentRoute.with(id: 1)
  # ^ hover:String
  qs = OrderQuerySet(OrderPlayer).new.order(:id)
  # ^ hover:OrderQuerySet(OrderPlayer)
  players = qs.to_a.select do |player|
    # ^ hover:Array(OrderPlayer)
    #                          ^ hover:OrderPlayer
    pname = player.name
    # ^ hover:String
    pname == "p"
  end
  _ = {route_path, players}
end

exercise_splats_and_comments
