class Greeter
  def greet(name : String) : String
    "hello, #{name}"
  end
end

g = Greeter.new
msg = g.greet("world")
puts msg
