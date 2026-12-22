# Control flow, scoping, verbatim, skip_file, escaping, and fresh variables.

# --- 1. Conditional branches (expression & declaration) ---
{% if 1 + 1 == 2 %}
  {% puts "@if_true yes" %}
  def cf_if_true; end
{% else %}
  {% puts "@if_true no" %}
  def cf_if_false; end
{% end %}

{% if false %}
  {% puts "@elsif branch1" %}
{% elsif nil %}
  {% puts "@elsif branch2" %}
{% elsif 0 %}
  {% puts "@elsif branch3" %}
  def cf_elsif_ok; end
{% else %}
  {% puts "@elsif branch4" %}
{% end %}

{% unless false %}
  {% puts "@unless_ok ran" %}
  def cf_unless_ok; end
{% end %}

# --- 2. Loops over arrays, tuples, hashes, ranges ---
{% for item, idx in [:alpha, :beta, :gamma] %}
  {% puts "@for_idx #{idx}:#{item.id}" %}
  def cf_item_{{ item.id }}; end
{% end %}

{% for k, v in {:a => 10, :b => 20} %}
  {% puts "@for_hash #{k.id}=#{v}" %}
{% end %}

{% for i in 1..3 %}
  {% puts "@for_range #{i}" %}
{% end %}

# --- 3. Variable persistence inside {% begin %} vs top-level isolation ---
{% begin %}
  {% acc = 0 %}
  {% for n in [1, 2, 3, 4] %}
    {% acc = acc + n %}
  {% end %}
  {% puts "@begin_sum #{acc}" %}
  def cf_sum_{{ acc }}; end
{% end %}

# Separate top-level {% %} blocks do not overwrite variables inside {% begin %}.
{% tmp_x = 42 %}
{% begin %}
  {% tmp_x = 7 %}
  {% puts "@begin_local #{tmp_x}" %}
{% end %}

# --- 4. Fresh variables (%var and indexed %var{k}) ---
macro check_fresh(label, a1, b1, a2, x1a, x1b, x2)
  {% puts "@fresh_uniq_#{label.id} #{a1.stringify != b1.stringify}" %}
  {% puts "@fresh_same_#{label.id} #{a1.stringify == a2.stringify}" %}
  {% puts "@fresh_idx_same_#{label.id} #{x1a.stringify == x1b.stringify}" %}
  {% puts "@fresh_idx_diff_#{label.id} #{x1a.stringify != x2.stringify}" %}
end

macro with_fresh(label)
  check_fresh({{ label }}, %a, %b, %a, %v{1}, %v{1}, %v{2})
  def cf_fresh_{{ label.id }}
    %a = 1
    %b = 2
    %v{1} = %a + %b
    %v{2} = %v{1} + 1
    %v{2}
  end
end

with_fresh(one)
with_fresh(two)

# --- 5. Escaped macro tags (2-stage macro generating a macro) ---
macro define_adder(suffix)
  macro add_{{ suffix.id }}(name)
    \{% puts "@escaped_{{ suffix.id }} #{name.id}" %}
    def cf_{{ suffix.id }}_\{{ name.id }}; end
  end
end

define_adder(gen)
add_gen(hello)

# --- 6. {% verbatim %} preserves inner macro syntax literally ---
macro make_verbatim_macro(mname)
  macro {{ mname.id }}(arg)
    {% verbatim do %}
      {% puts "@verbatim #{arg.id}" %}
      def cf_verb_{{ arg.id }}; end
    {% end %}
  end
end

make_verbatim_macro(run_verb)
run_verb(world)

# --- 7. {% skip_file %} stops only the enclosing scope ---
module SkippedScope
  def before_skip; end
  {% puts "@skip_before yes" %}
  {% skip_file %}
  {% puts "@skip_after should_not_run" %}
  def after_skip; end
end

class AfterSkippedScope
  {% puts "@after_skipped_scope yes" %}
  def still_here; end
end
