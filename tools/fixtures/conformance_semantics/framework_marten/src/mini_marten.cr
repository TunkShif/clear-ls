# Minimal reproduction of Marten::Conf::Settings `namespace` macro reopening
# `::MiniMarten::Conf::GlobalSettings` with a narrower body type, plus
# Marten::Model Querying/Persistence `included -> extend ClassMethods` and
# `@type`-based Query::Set({{ @type }}) inference.
module MiniMarten
  module Conf
    class GlobalSettings
      @@namespaces = [] of String

      property debug : Bool = false

      def self.register_settings_namespace(name : String) : Nil
        @@namespaces << name
      end
    end

    abstract class Settings
      macro namespace(ns)
        {% sanitized_ns = ns.is_a?(StringLiteral) || ns.is_a?(SymbolLiteral) ? ns.id : nil %}
        {% if sanitized_ns.is_a?(NilLiteral) %}{% raise "Invalid namespace" %}{% end %}

        MiniMarten::Conf::GlobalSettings.register_settings_namespace({{ sanitized_ns.stringify }})

        class ::MiniMarten::Conf::GlobalSettings
          def {{ sanitized_ns }} : ::MiniMarten::Conf::Settings
            @{{ sanitized_ns }} ||= ::{{ @type }}.new
          end
        end
      end
    end
  end

  def self.settings : Conf::GlobalSettings
    @@settings ||= Conf::GlobalSettings.new
  end

  def self.configure(env : Symbol? = nil, & : Conf::GlobalSettings ->) : Nil
    yield settings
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
          extend MiniMarten::DB::Model::Querying::ClassMethods
        end

        module ClassMethods
          def _base_queryset
            {% begin %}
              {% if @type.abstract? %}
                raise "abstract"
              {% else %}
                MiniMarten::DB::Query::Set({{ @type }}).new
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
          extend MiniMarten::DB::Model::Persistence::ClassMethods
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

      macro db_table(name)
        def self.db_table : String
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
