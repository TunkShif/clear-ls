require "./h"

# Inline macro templates inside regular `def` bodies (#60):
# `@type`, `@def`, generic parameters, `forall` free vars, and stdlib
# `Tuple` / `NamedTuple` synthetic `T`.

abstract class DefMacroBase
  def self.make_helper
    {% begin %}
      {% if @type.abstract? %}
        raise "abstract"
      {% else %}
        {{ @type }}::Helper.new
      {% end %}
    {% end %}
  end
end

class DefMacroUser < DefMacroBase
  class Helper
    def find : DefMacroUser?
      cond ? DefMacroUser.new : nil
    end
  end
end

class DefMacroPost < DefMacroBase
  class Helper
    def find : DefMacroPost?
      cond ? DefMacroPost.new : nil
    end
  end
end

class DefMacroQuerySet(M)
  def get(id : Int32) : M?
    cond ? M.new : nil
  end
end

module DefMacroQuerying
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
          {{ @type }}::QuerySet.new
        {% end %}
      {% end %}
    end
  end
end

abstract class DefMacroModel
  include DefMacroQuerying

  macro inherited
    class QuerySet < DefMacroQuerySet({{ @type }})
    end
  end
end

class DefMacroAccount < DefMacroModel
end

class DefMacroReflect
  def inspect_sig(a : Int32, b : String)
    {% if @def.args.size == 2 %}
      {{ @def.name.stringify }}
    {% else %}
      0
    {% end %}
  end
end

module DefMacroBoxed(E)
  MOD_TAG = "boxed"

  def pick(x : U) forall U
    {% if E <= Int32 %}
      {% if U <= String %}
        {{ MOD_TAG }}
      {% else %}
        1
      {% end %}
    {% else %}
      nil
    {% end %}
  end
end

class DefMacroIntBox
  include DefMacroBoxed(Int32)
end

class DefMacroStrBox
  include DefMacroBoxed(String)
end

struct DefMacroSpan(B, E)
  def kind_val
    {% if B.nilable? %}
      nil
    {% else %}
      1
    {% end %}
  end
end

__t(DefMacroUser.make_helper)
__t(DefMacroUser.make_helper.find)
__t(DefMacroPost.make_helper)
__t(DefMacroPost.make_helper.find)
__t(DefMacroAccount.get(1))
__t(DefMacroReflect.new.inspect_sig(1, "x"))
__t(DefMacroIntBox.new.pick("hi"))
__t(DefMacroIntBox.new.pick(true))
__t(DefMacroStrBox.new.pick("hi"))
__t(DefMacroSpan(Int32, Int32).new.kind_val)
__t(DefMacroSpan(Int32?, Int32).new.kind_val)

# Real stdlib Tuple & NamedTuple inline def-body macros
tup = {1, "a"}
__t(tup.size)
__t(tup.last)
__t(tup.first?)
__t(tup.map { |x| x.to_s })

nt = {a: 1, b: "x"}
__t(nt.keys)
__t(nt.to_h)
__t(nt.fetch(:a) { 0 })
