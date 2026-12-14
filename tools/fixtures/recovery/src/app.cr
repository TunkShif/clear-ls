class User
  property foo : String = ""
end

def produce(& : String ->)
  yield "hi"
end

def use_block
  produce do |x|
    u = User.new
    u.foo = "ok"
  end
end

macro memoize(method)
  def {{method.name}} : {{method.return_type}}
    {{method.body}}
  end
end

class Service
  memoize def foo : Int32
    1
  end

  def bar : String
    "hi"
  end
end

class Coll
  def m
    e = {} of String => Int32
    a = 1
  end

  def n
    b = 2
  end
end
