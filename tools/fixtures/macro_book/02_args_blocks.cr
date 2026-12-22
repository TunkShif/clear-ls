# Macro arguments, defaults, splats, double-splats, named args, blocks, and call forms.

# --- 1. Positional, defaults, and external/internal param names ---
macro m_pos(a, b = 10, ext inner = :def)
  {% puts "@pos #{a}|#{b}|#{inner.id}" %}
end

m_pos(1)
m_pos(1, 2)
m_pos(1, 2, :custom)
m_pos(1, ext: :named_ext)

# --- 2. Splat + post-splat named args + double splat ---
macro m_splat(first, *rest, tail = :none, **opts)
  {% puts "@splat #{first}|#{rest.size}:#{rest.join(",")}|#{tail.id}|#{opts.keys.sort.join(",")}" %}
end

m_splat(1)
m_splat(1, 2, 3)
m_splat(1, 2, tail: :end, a: 10, b: 20)
m_splat(1, z: 9, a: 1)

# --- 3. Command-style call vs parenthesized call ---
macro m_cmd(x, y)
  {% puts "@cmd #{x.id}+#{y.id}" %}
  def cmd_{{ x.id }}_{{ y.id }}; end
end

m_cmd foo, bar
m_cmd(baz, qux)

# --- 4. Module [] index-style macro call ---
module IndexGen
  macro [](*types)
    {% puts "@index_macro #{types.size}:#{types.map(&.stringify).join(",")}" %}
    {% for t in types %}
      def idx_{{ t.id.downcase }}; end
    {% end %}
  end
end

IndexGen[Int32, String]

# --- 5. Block arguments and yield ---
macro m_block(prefix, &block)
  {% puts "@block_args #{prefix.id}:#{block.args.map(&.stringify).join(",")}" %}
  def blk_{{ prefix.id }}(x)
    {{ yield }}
  end
end

m_block(alpha) do |v|
  x + 1
end

macro m_yield_arg(name)
  def yld_{{ name.id }}
    {{ yield 42 }}
  end
end

m_yield_arg(beta) do |n|
  {% puts "@yield_arg #{n}" %}
  {{ n }}
end

# --- 6. Declaration-as-arg and keyword named args ---
macro m_decl(decl, if cond = nil, unless neg = nil)
  {% puts "@decl #{decl.class_name}|#{decl.var}|#{decl.type}|if=#{cond}|unless=#{neg}" %}
  def decl_{{ decl.var }} : {{ decl.type }}
    raise ""
  end
end

m_decl(count : Int32, if: :ready, unless: :skip)

macro m_wrap_def(defn)
  {% puts "@wrap_def #{defn.class_name}|#{defn.name}|#{defn.args.size}" %}
  {{ defn }}
end

class WrappedHost
  m_wrap_def def computed(a : Int32, b : String) : Int32
    a
  end
end

# --- 7. Generated method overload shapes (positional, splat, double-splat) ---
class OverloadHost
  macro gen_overloads
    def ov_plain(a, b); end
    def ov_splat(a, *rest); end
    def ov_double(a, **opts); end
    def ov_all(a, *rest, **opts); end
    def ov_multi(a); end
    def ov_multi(a, b); end
  end

  gen_overloads
end
