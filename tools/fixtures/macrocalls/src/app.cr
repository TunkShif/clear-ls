abstract class Base
  # Sets a namespace.
  macro namespace(ns)
  end
end

module Mixin
  macro mixed_in(x)
  end
end

class Storage
  getter capacity = 1
end

class Disk < Storage
  getter rpm = 7200
end

class Settings < Base
  include Mixin

  macro own(x)
  end

  namespace :dian
  mixed_in :m
  own :o
end

class Holder
  @disk : Disk?

  def storage : Storage
    if disk = @disk
      disk
    else
      @disk = Disk.new
    end
  end
end

abstract class Shape
end

class Circle < Shape
  property radius = 1
end

class Draw
  def run(s : Shape, h : Holder)
    s.radius = 2
    h.storage.
  end
end
