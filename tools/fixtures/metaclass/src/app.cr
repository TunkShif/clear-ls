module Querying
  macro included
    extend Querying::ClassMethods
  end

  module ClassMethods
    # Returns all records.
    def all : String
      "all"
    end

    # Sets the database table name.
    def db_table(name : Symbol) : Nil
    end
  end
end

abstract class BaseModel
  include Querying

  macro inherited
    macro finished
      class ::{{ @type }}
      end
    end
  end
end

class Session < BaseModel
  db_table :sessions
  @count = 0
  @@tag = "v1"

  def inspect_state(label = Registry.lookup)
    c = @count
    t = @@tag
    l = label
  end
end

module Registry
end

def Registry.lookup : String
  "ok"
end

res = Session.all
reg = Registry.lookup
s = Session.new
