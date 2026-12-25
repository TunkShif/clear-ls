# Minimal reproduction of Avram's `table do column ... end`, two-stage `setup(...)`
# expansion, `BaseQueryTemplate.setup`, and `UserQuery < User::BaseQuery` chains.
module MiniAvram
  module Queryable(T)
    include Enumerable(T)

    def each(& : T ->) : Nil
    end
  end

  class BaseQueryTemplate
    macro setup(type, columns)
      class ::{{ type }}::BaseQuery
        include MiniAvram::Queryable({{ type }})

        {% for col in columns %}
          def {{ col[:name] }}(value : {{ col[:type] }}) : self
            self
          end
        {% end %}
      end
    end
  end

  abstract class Model
    macro inherited
      COLUMNS = [] of Nil
    end

    macro column(type_decl)
      {% COLUMNS << {name: type_decl.var, type: type_decl.type} %}
    end

    macro setup_getters(columns)
      {% for col in columns %}
        getter {{ col[:name] }} : {{ col[:type] }}
      {% end %}

      def initialize(
        {% for col in columns %}
          @{{ col[:name] }} : {{ col[:type] }},
        {% end %}
      )
      end
    end

    macro setup_model
      setup_getters({{ COLUMNS }})
      MiniAvram::BaseQueryTemplate.setup({{ @type }}, {{ COLUMNS }})
    end

    macro table
      {{ yield }}
      setup_model
    end
  end
end

class User < MiniAvram::Model
  table do
    column email : String
    column admin : Bool?
  end

  def admin? : Bool?
    admin
  end
end

class UserQuery < User::BaseQuery
  def active : self
    self
  end
end
