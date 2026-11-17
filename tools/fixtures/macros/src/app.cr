lib LibDemo
  fun abs(x : Int32) : Int32
end

class Box
  def initialize(@size : Int32)
  end

  def measure
    {% if flag?(:win32) %}
      wide = "w".size
      wide
    {% else %}
      label = "box".upcase
      LibDemo.abs(label.size + @size)
    {% end %}
  end

  {% if flag?(:linux) || flag?(:darwin) %}
    def unix_name
      name = "unix"
      name.capitalize
    end
  {% end %}
end

v = {% if flag?(:win32) %} "w" {% else %} 1 {% end %}
n = Box.new(2).measure
