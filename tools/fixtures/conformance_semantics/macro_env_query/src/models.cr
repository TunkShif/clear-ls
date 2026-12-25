# Minimal, neutralized reproduction of the two-stage schema/query-builder macro
# pattern (yielded column declarations + BaseQuery template + Enumerable(T)
# chaining) inspired by Avram (https://luckyframework.org/).
module MiniORM
  module Queryable(T)
    include Enumerable(T)

    def each(& : T ->) : Nil
    end
  end

  class BaseQueryTemplate
    macro setup(type, fields)
      class ::{{ type }}::BaseQuery
        include MiniORM::Queryable({{ type }})

        {% for fld in fields %}
          def {{ fld[:name] }}(value : {{ fld[:type] }}) : self
            self
          end
        {% end %}
      end
    end
  end

  abstract class Model
    macro inherited
      FIELDS = [] of Nil
    end

    macro field(type_decl)
      {% FIELDS << {name: type_decl.var, type: type_decl.type} %}
    end

    macro setup_accessors(fields)
      {% for fld in fields %}
        getter {{ fld[:name] }} : {{ fld[:type] }}
      {% end %}

      def initialize(
        {% for fld in fields %}
          @{{ fld[:name] }} : {{ fld[:type] }},
        {% end %}
      )
      end
    end

    macro finalize_schema
      setup_accessors({{ FIELDS }})
      MiniORM::BaseQueryTemplate.setup({{ @type }}, {{ FIELDS }})
    end

    macro schema
      {{ yield }}
      finalize_schema
    end
  end
end

class Account < MiniORM::Model
  schema do
    field handle : String
    field verified : Bool?
  end

  def verified? : Bool?
    verified
  end
end

class AccountQuery < Account::BaseQuery
  def active : self
    self
  end
end
