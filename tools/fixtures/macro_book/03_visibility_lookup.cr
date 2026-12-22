# Visibility propagation, macro lookup precedence, qualified calls, and builtins.

# --- 1. Visibility modifiers propagating across macro calls & inline macros ---
macro mk_fn(name)
  def {{ name.id }}; end
end

macro mk_pair(a, b)
  def {{ a.id }}; end
  def {{ b.id }}; end
end

class VisHost
  mk_fn pub_from_macro
  private mk_fn priv_from_macro
  protected mk_fn prot_from_macro
  private mk_pair priv_a, priv_b

  {% for n in [:priv_loop_1, :priv_loop_2] %}
    private def {{ n.id }}; end
  {% end %}

  {% if true %}
    protected def prot_if; end
  {% end %}

  macro emit_explicit_vis
    private def inner_priv; end
    protected def inner_prot; end
    def inner_pub; end
  end

  emit_explicit_vis
end

# --- 2. Macro lookup precedence ---
macro which_macro
  {% puts "@lookup_top top" %}
end

module LookupModA
  macro which_macro
    {% puts "@lookup_mod mod_a" %}
  end
end

module LookupModB
  macro which_macro
    {% puts "@lookup_mod mod_b" %}
  end
end

class LookupBase
  macro which_macro
    {% puts "@lookup_base base" %}
  end
end

class LookupChild < LookupBase
  include LookupModA
  include LookupModB
  # Last included module beats earlier module and superclass.
  which_macro
end

class LookupOwn < LookupBase
  include LookupModA

  macro which_macro
    {% puts "@lookup_own own" %}
  end

  which_macro
end

module OuterNS
  macro ns_macro
    {% puts "@lookup_ns outer_ns:#{@type}" %}
  end

  class InnerClass
    OuterNS.ns_macro
  end
end

# --- 3. Qualified macro calls ---
module QualMod
  macro tag(label)
    {% puts "@qual #{label.id}:#{@type}" %}
    def qual_{{ label.id }}; end
  end
end

class QualCaller
  QualMod.tag(from_caller)
  ::which_macro
end

# --- 4. Reopening a class and invoking an earlier-defined macro ---
class ReopenTarget
  macro add_getter_like(name)
    def {{ name.id }}; end
  end
end

class ReopenTarget
  add_getter_like(first_open)
end

class ReopenTarget
  add_getter_like(second_open)
end

# --- 5. Stdlib builtin macros vs custom shadowed macro ---
class BuiltinUser
  getter g : Int32 = 1
  setter s : String = ""
  property p : Bool = true
  getter? flag : Bool = false
  property! lazy : String
end

# cls-decl: M:BookPoint.new <missing>  compiler synthesizes .new from initialize; clear-ls synthesizes constructors in Types::Infer
record BookPoint, x : Int32, y : Int32

class ShadowGetter
  macro getter(name)
    {% puts "@shadow_getter #{name.id}" %}
    def custom_{{ name.id }}; end
  end

  getter(alpha)
end
