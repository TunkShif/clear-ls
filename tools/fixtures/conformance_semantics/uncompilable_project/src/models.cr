# Neutralized primitives: macros inspired by Lucky/Avram (https://luckyframework.org/)
# and Marten (https://martenframework.com/), plus standard Crystal types/methods.
module AppEnv
  macro register_env(name)
    def AppEnv.{{ name.id }}? : Bool
      current == {{ name.id.stringify }}
    end
  end

  def self.current : String
    ENV.fetch("APP_ENV", "development")
  end

  register_env :development
end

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
end

module MiniWeb
  module Conf
    class GlobalConfig
      property debug : Bool = false
    end

    abstract class Settings
      macro namespace(ns)
        {% sanitized_ns = ns.is_a?(StringLiteral) || ns.is_a?(SymbolLiteral) ? ns.id : nil %}
        class ::MiniWeb::Conf::GlobalConfig
          def {{ sanitized_ns }} : ::MiniWeb::Conf::Settings
            @{{ sanitized_ns }} ||= ::{{ @type }}.new
          end
        end
      end
    end
  end

  def self.config : Conf::GlobalConfig
    @@config ||= Conf::GlobalConfig.new
  end

  def self.configure(& : Conf::GlobalConfig ->) : Nil
    yield config
  end

  abstract class Record
    module Querying
      macro included
        extend MiniWeb::Record::Querying::ClassMethods
      end

      module ClassMethods
        def get(**kwargs) : self?
          ([] of self).first?
        end

        def create(**kwargs) : self
          new
        end
      end
    end

    include Querying

    macro field(name, kind)
      {% if kind == :bool %}
        property? {{ name.id }} : Bool = false
      {% elsif kind == :string %}
        property {{ name.id }} : String = ""
      {% end %}
    end
  end
end

module Plugin
  class Settings < MiniWeb::Conf::Settings
    namespace :plugin
    property endpoint_url = ""
    property auth_token = ""
  end
end

class ChannelConfig < MiniWeb::Record
  field :channel_id, :string
  field :alerts_enabled, :bool
end

# Non-macro standard Crystal types: generics, methods, overloads
class Wrapper(T)
  getter value : T

  def initialize(@value : T)
  end

  def self.wrap(v : U) : Wrapper(U) forall U
    Wrapper(U).new(v)
  end
end

class Item
  getter title : String

  def initialize(@title : String)
  end

  def label : String
    "item:#{@title}"
  end
end

def format_greeting(name : String, excited : Bool = false) : String
  excited ? "#{name}!" : name
end
