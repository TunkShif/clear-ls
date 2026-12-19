module MacroAccessorDemo
  record Point, x : Int32, y : Int32

  class Box
    property label = "demo"
    getter size = 10
  end

  def self.demo
    box = Box.new
    box.label
  end
end
