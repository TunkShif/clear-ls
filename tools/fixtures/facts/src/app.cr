require "http/client"

enum Color
  Red
  Green
end

class Wrapper
  def initialize(@s : String)
  end

  forward_missing_to @s
end

a = Color::Red.to_i8
b = 1 + 2
c = Color::Red.red?
d = Wrapper.new("x").upcase
e = HTTP::Client.get("http://localhost")
puts a, b, c, d, e
