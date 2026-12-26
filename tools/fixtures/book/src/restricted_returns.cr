require "./h"
def u : Int32 | String
  1
end
__t(u)
abstract class Base; end
class Foo < Base; end
def n : Foo?
  Foo.new
end
__t(n) # opal: (Foo | Nil)  leaf nilable: the annotation is the contract
def n2 : Base?
  Foo.new
end
__t(n2)
abstract class Shape
  abstract def area : Number
end
class Sq < Shape
  def area : Number
    1.5
  end
end
class Ci < Shape
  def area : Number
    2.5
  end
end
def c : Bool
  rand < 0.5
end
s = c ? Sq.new : Ci.new
__t(s.area)
class Bar < Base; end
class Pl
  def m : Base
    Foo.new
  end
end
class Pl2 < Pl
  def m : Base
    Bar.new
  end
end
__t(Pl.new.m) # opal: Base  overridden def: no virtual identity (#17)
__t((c ? Pl.new : Pl2.new).m)
