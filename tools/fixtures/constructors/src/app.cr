class B
  def initialize(@x : Int32)
  end

  def self.new(x : Int32)
    "custom"
  end
end

class A
  # Makes an A.
  def initialize(@x : Int32)
  end

  def self.new(s : String)
    new(s.size)
  end
end

class Foo
  property name = "my name"
  getter? ok = true
  @count = 0
end

b = B.new(1)
a = A.new(1)
foo = Foo.new
n = foo.name
A.new(2)
al = Foo.allocate

class Panel
  @made = make_a

  def made
    @made
  end
end

def make_a
  A.new(1)
end
