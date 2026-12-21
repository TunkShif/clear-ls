# Escaped macro tags (`\{%`, `\{{`) and `{% verbatim do %}`.

macro _esc_gen_if(id, val)
  \{% if {{ val }} > 0 %}
    \{% puts "@CASE\t#{ {{ id.stringify }} }\tSHAPE\tEscapedIf|val=#{ {{ val }} }" %}
    \{% puts "@CASE\t#{ {{ id.stringify }} }\tEMIT\t#{ {{ val }}.stringify }" %}
  \{% end %}
end

# CASE:esc_if
_esc_gen_if esc_if, 42

macro _esc_gen_for(id, arr)
  \{% begin %}
    \{% __acc = [] of NumberLiteral %}
    \{% for x in {{ arr }} %}
      \{% __acc << x * 2 %}
    \{% end %}
    \{% puts "@CASE\t#{ {{ id.stringify }} }\tSHAPE\tEscapedFor|res=#{__acc.join(",")}" %}
    \{% puts "@CASE\t#{ {{ id.stringify }} }\tEMIT\t#{__acc.join(",").stringify}" %}
  \{% end %}
end

# CASE:esc_for
_esc_gen_for esc_for, [1, 2, 3]

macro _esc_gen_nested_macro(id, val)
  macro __esc_nested_inner(y)
    \{% puts "@CASE\t#{ {{ id.stringify }} }\tSHAPE\tEscapedNested|lit=\{{ y }}|val=#{y}" %}
    \{% puts "@CASE\t#{ {{ id.stringify }} }\tEMIT\t#{y.stringify}" %}
  end
  __esc_nested_inner({{ val }})
end

# CASE:esc_nested_macro
_esc_gen_nested_macro esc_nested_macro, 99

macro _esc_verbatim(id)
  {% verbatim do %}
    {% puts "@CASE\tesc_verbatim\tSHAPE\tVerbatim|ok=true" %}
    {% puts "@CASE\tesc_verbatim\tEMIT\t\"verbatim\"" %}
  {% end %}
end

# CASE:esc_verbatim
_esc_verbatim esc_verbatim
