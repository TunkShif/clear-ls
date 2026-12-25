record Point, x : Int32, y : Int32

class Wrapper
  def initialize(@inner : String)
  end

  forward_missing_to @inner
end

class Metrics
  {% for name in %w(hits misses) %}
    getter {{name.id}} : Int32 = 0
  {% end %}
end

def run_macros : String
  pt = Point.new(3, 4)
  # ^ hover:Point
  px = pt.x
  # ^ hover:Int32
  wrap = Wrapper.new("abc")
  up = wrap.upcase
  # ^ hover:String
  #         ^ def:string.cr
  metrics = Metrics.new
  cnt = metrics.hits
  # ^ hover:Int32
  # scratch
  "#{px} #{up} #{cnt}"
end

run_macros
