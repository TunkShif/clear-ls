require "./models/user"
require "./shapes"
require "json"

module Demo
  def self.describe_shape(s : Shape) : String
    "area=#{s.area}"
  end

  def self.run : String
    user = Models::User.new("Ada", 30)
    role = Models::User::ROLE
    msg = user.greet("Hello", true)
    shapes = [Square.new(4), Circle.new(2)] of Shape
    first = shapes.first
    desc = describe_shape(first)
    names = [user.name].map { |n| n.upcase }
    # scratch line for completion/signature probes
    "#{msg} #{role} #{desc} #{names.size}"
  end
end

Demo.run
