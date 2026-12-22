# Compile-time constant mutations across macro calls, hooks, and finished.

# --- 1. Array constant mutated across calls and read in macro finished ---
module Registry
  ITEMS = [] of Symbol

  macro register(name)
    {% ITEMS << name.id.symbolize %}
  end

  macro finished
    {% puts "@reg_items #{ITEMS.map(&.id).join(",")}" %}
    {% puts "@reg_via_const #{Registry.constant(:ITEMS).size}" %}
    {% for item in ITEMS %}
      def self.has_{{ item.id }}? : Bool
        true
      end
    {% end %}
  end
end

Registry.register(:alpha)
Registry.register(:beta)
Registry.register(:gamma)

# --- 2. Hash constant mutated via macro inherited hook ---
class Command
  MAP = {} of String => String

  macro inherited
    {% MAP[@type.name.underscore.stringify] = @type.name.stringify %}
  end

  macro finished
    {% puts "@cmd_keys #{MAP.keys.sort.join(",")}" %}
    {% for k, v in MAP %}
      {% puts "@cmd_val_#{k.id} #{v}" %}
      def self.run_{{ k.id }} : String
        {{ v }}
      end
    {% end %}
  end
end

class BuildCmd < Command; end
class TestCmd < Command; end

# --- 3. Class-local mutable array accumulated by macro calls ---
class FieldSchema
  FIELDS = [] of Symbol

  macro field(decl)
    {% FIELDS << decl.var.symbolize %}
    getter {{ decl }}
  end

  macro finalize_fields
    {% puts "@schema_fields #{FIELDS.map(&.id).join(",")}" %}
    def field_count : Int32
      {{ FIELDS.size }}
    end
  end

  field id : Int32 = 0
  field title : String = ""
  finalize_fields
end
