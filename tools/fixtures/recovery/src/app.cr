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

class RecoveryError < Exception
end

def classify(x : String | Int32)
  case x
  when String
    y = "s"
  when Int32
    n = x
  end
end

def run_rescue
  val = 1
rescue ex : RecoveryError
  caught = ex
ensure
  done = 1
end

class BranchNode
  def body : String
    "ok"
  end
end

def each_branch(& : BranchNode ->)
  yield BranchNode.new
end

def inspect_when_var
  each_branch do |when|
    bval = when.body
  end
end
