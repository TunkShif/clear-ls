class QuerySet(M)
  def get(id : Int32) : M?
    nil
  end
end

module Querying
  macro included
    extend ClassMethods
  end

  module ClassMethods
    def get(id : Int32)
      default_queryset.get(id)
    end

    def default_queryset
      unscoped
    end

    def unscoped
      {% begin %}
        {% if @type.abstract? %}
          raise "abstract"
        {% else %}
          {{ @type }}::ModelQuerySet.new
        {% end %}
      {% end %}
    end
  end
end

abstract class Model
  include Querying

  macro inherited
    class ModelQuerySet < QuerySet({{ @type }})
    end
  end
end

class User < Model
  def email : String
    "u@example.com"
  end
end

def run
  u = User.get(1)
  tup = {1, "a"}
  m = tup.map { |x| x.to_s }
  nt = {a: 1, b: "x"}
  h = nt.to_h
  {u, m, h}
end
