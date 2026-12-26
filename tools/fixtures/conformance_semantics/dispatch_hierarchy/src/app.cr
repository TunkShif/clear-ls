abstract class Animal
  # Returns the animal's sound.
  abstract def speak : String

  def greet : String
    "says: #{speak}"
  end
end

class Dog < Animal
  def speak : String
    "woof"
  end

  def greet : String
    super + "!"
  end
end

class Cat < Animal
  def speak : String
    "meow"
  end
end

def announce(a : Animal) : String
  a.speak
  # ^ def:src/app.cr:3 hover:String
end

def run_all : String
  d = Dog.new
  c = Cat.new
  s1 = announce(d)
  # ^ hover:String
  #    ^ def:src/app.cr:26
  s2 = d.greet
  # ^ hover:String
  #      ^ def:src/app.cr:15
  s3 = c.speak
  # ^ hover:String
  #      ^ def:src/app.cr:21
  "#{s1} #{s2} #{s3}"
end

run_all

module Persistable
  abstract def save : Bool
end

abstract class BaseStore
  include Persistable
end

class MemoryStore < BaseStore
  def save : Bool
    true
  end
end

class VisibilityDemo
  private def render_secret : String
    "secret"
  end

  def render_public : String
    render_secret
  end

  def exercise_vis : Nil
    # scratch_vis
    _ = render_public
  end
end

_ = {MemoryStore.new.save, VisibilityDemo.new.render_public}
