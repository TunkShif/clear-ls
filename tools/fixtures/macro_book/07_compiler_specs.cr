# flags: macro_book_flag
# Adapted Crystal compiler macro semantic edge cases.

# --- 1. Compile-time flags and version comparison ---
{% puts "@flag_set #{flag?(:macro_book_flag)}" %}
{% puts "@flag_unset #{flag?(:not_a_real_flag)}" %}
{% puts "@cmp_gt #{compare_versions("1.22.0", "1.20.0")}" %}
{% puts "@cmp_eq #{compare_versions("1.2.3", "1.2.3")}" %}
{% puts "@cmp_lt #{compare_versions("0.9.0", "1.0.0")}" %}

# --- 2. Recursive macro expansion ---
macro countdown(n)
  {% if n > 0 %}
    def step_{{ n }} : Int32
      {{ n }}
    end
    countdown({{ n - 1 }})
  {% else %}
    {% puts "@countdown done" %}
  {% end %}
end

class RecursiveHost
  countdown(3)
end

# --- 3. Tuple & NamedTuple iteration ---
{% for k, v in {host: "localhost", port: 8080} %}
  {% puts "@nt_iter #{k}=#{v}" %}
{% end %}

{% for a, b in [{1, :one}, {2, :two}] %}
  {% puts "@tup_unpack #{a}:#{b.id}" %}
{% end %}

# --- 4. Macro-generated enum methods ---
enum Status
  Pending
  Active
  Done

  {% for m in @type.constants %}
    def {{ m.underscore }}? : Bool
      self == {{ m }}
    end
  {% end %}
end

# --- 5. Macro-generated lib declarations ---
lib LibBookDemo
  {% for name in ["demo_init", "demo_free"] %}
    fun {{ name.id }}(x : Int32) : Int32
  {% end %}
end

# --- 6. ASTNode#is_a? hierarchy checks inside declaration macros ---
macro inspect_kind(node)
  {% puts "@isa_#{node.stringify} num=#{node.is_a?(NumberLiteral)}|ast=#{node.is_a?(ASTNode)}|call=#{node.is_a?(Call)}|id=#{node.is_a?(MacroId)}" %}
end

inspect_kind(42)
inspect_kind(foo(1))

# --- 7. Combined method_added + annotation + mutable constant + finished ---
annotation Route
end

class Router
  ROUTES = [] of String

  macro method_added(method)
    {% if ann = method.annotation(Route) %}
      {% ROUTES << "#{ann[0].id}:#{method.name.id}" %}
    {% end %}
  end

  @[Route("/home")]
  def home; end

  def helper; end

  @[Route("/about")]
  def about; end

  macro finished
    {% puts "@routes #{ROUTES.join(",")}" %}
    def self.route_count : Int32
      {{ ROUTES.size }}
    end
  end
end
