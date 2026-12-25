module Demo
  abstract class Shape
    abstract def area : Int32

    def label : String
      "shape(#{area})"
    end
  end

  class Square < Shape
    def initialize(@side : Int32)
    end

    def area : Int32
      @side * @side
    end
  end

  class Circle < Shape
    def initialize(@radius : Int32)
    end

    def area : Int32
      @radius * @radius * 3
    end
  end

  alias ShapeList = Array(Shape)
end
