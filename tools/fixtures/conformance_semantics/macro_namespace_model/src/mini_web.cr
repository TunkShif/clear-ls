# Minimal, neutralized reproduction of:
# 1. Settings `namespace` macro reopening root-qualified `GlobalConfig` with a
#    narrower concrete body type behind an abstract return annotation.
# 2. Model `included -> extend ClassMethods` with `@type`-based generic QuerySet
#    and field-generator macros.
# Pattern credit: Marten web framework (https://martenframework.com/).
module MiniWeb
  module Conf
    class GlobalConfig
      @@namespaces = [] of String

      property debug : Bool = false

      def self.register_namespace(name : String) : Nil
        @@namespaces << name
      end
    end

    abstract class Settings
      macro namespace(ns)
        {% sanitized_ns = ns.is_a?(StringLiteral) || ns.is_a?(SymbolLiteral) ? ns.id : nil %}
        {% if sanitized_ns.is_a?(NilLiteral) %}{% raise "Invalid namespace" %}{% end %}

        MiniWeb::Conf::GlobalConfig.register_namespace({{ sanitized_ns.stringify }})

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

  def self.configure(env : Symbol? = nil, & : Conf::GlobalConfig ->) : Nil
    yield config
  end

  module DB
    module Query
      class Set(M)
        @rows = [] of M

        def get(**kwargs) : M?
          @rows.first?
        end

        def filter(**kwargs) : Set(M)
          self
        end

        def first : M?
          @rows.first?
        end
      end
    end

    abstract class Model
      module Querying
        macro included
          extend MiniWeb::DB::Model::Querying::ClassMethods
        end

        module ClassMethods
          def _base_queryset
            {% begin %}
              {% if @type.abstract? %}
                raise "abstract"
              {% else %}
                MiniWeb::DB::Query::Set({{ @type }}).new
              {% end %}
            {% end %}
          end

          def default_queryset
            _base_queryset
          end

          def get(**kwargs)
            default_queryset.get(**kwargs)
          end

          def filter(**kwargs)
            default_queryset.filter(**kwargs)
          end

          def all
            default_queryset
          end
        end
      end

      module Persistence
        macro included
          extend MiniWeb::DB::Model::Persistence::ClassMethods
        end

        module ClassMethods
          def create(**kwargs)
            object = new(**kwargs)
            object.save
            object
          end
        end

        def save : Bool
          true
        end
      end

      include Querying
      include Persistence

      macro table_name(name)
        def self.table_name : String
          {{ name.id.stringify }}
        end
      end

      macro field(name, kind, default = nil)
        {% if kind == :bool %}
          property? {{ name.id }} : Bool = {{ default == nil ? false : default }}
        {% elsif kind == :string %}
          property {{ name.id }} : String = {{ default == nil ? "" : default }}
        {% elsif kind == :big_int %}
          property {{ name.id }} : Int64? = nil
        {% end %}
      end
    end
  end
end
