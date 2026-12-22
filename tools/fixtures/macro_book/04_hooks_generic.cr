# Declaration hooks (inherited, included, extended, method_added, finished)
# and generic module / superclass type parameters (#29 Track 2).

# --- 1. macro inherited (chain + reopening idempotency) ---
class GrandParent
  macro inherited
    {% puts "@inh_gp #{@type}" %}
    def from_gp; end
  end
end

class Parent < GrandParent
  macro inherited
    {% puts "@inh_p #{@type}" %}
    def from_p; end
  end
end

class Child < Parent
end

# Reopening Child must NOT re-fire inherited hooks.
class Child
  def child_extra; end
end

# --- 2. macro included & macro extended ---
module IncMod
  macro included
    {% puts "@inc #{@type}" %}
    def from_inc; end
  end

  macro extended
    {% puts "@ext #{@type}" %}
    def from_ext; end
  end
end

class MixinUser
  include IncMod
  extend IncMod
end

# --- 3. macro method_added (non-reentrancy + annotations) ---
annotation Tracked
end

class MethodWatcher
  macro method_added(method)
    {% puts "@madded #{method.name}:#{method.args.size}:#{!method.annotation(Tracked).nil?}" %}
    def wrapped_{{ method.name }}; end
  end

  @[Tracked]
  def alpha(x : Int32); end

  def beta; end

  # Class methods do not trigger method_added.
  def self.ignored_cls; end
end

# --- 4. macro finished ---
class FinBase
  macro finished
    {% puts "@fin_subs #{FinBase.all_subclasses.map(&.name).sort.join(",")}" %}
    {% for sub in FinBase.all_subclasses %}
      class ::{{ sub }}
        def fin_tag; end
      end
    {% end %}
  end
end

class FinA < FinBase; end
class FinB < FinBase; end

# --- 5. Generic module type params in macro included (#29 Track 2) ---
class ModelUser
  alias PK = Int64
  TABLE = "users"

  class NestedMeta; end

  def valid? : Bool
    true
  end
end

module Queryable(T)
  macro included
    {% puts "@gen_inc_#{@type} T=#{T}|cls=#{T.class_name}|name=#{T.name}|has_valid=#{T.has_method?(:valid?)}|pk=#{T::PK}|tbl=#{T::TABLE}|nested=#{T::NestedMeta}" %}

    def self.find(id : {{ T::PK }}) : {{ T }}
      raise ""
    end

    def first : {{ T }}?
      nil
    end
  end
end

class UserQuery
  include Queryable(ModelUser)
  {% puts "@gen_body_t #{T}" %}
end

# Multi-parameter generic module & nested generic / union args
module PairMod(A, B)
  macro included
    {% puts "@gen_pair_#{@type} A=#{A}|B=#{B}|B_nil=#{B.nilable?}" %}
    def pair_a : {{ A }}; raise ""; end
    def pair_b : {{ B }}; raise ""; end
  end
end

class PairHolder
  include PairMod(Array(Int32), String?)
end

# Transitive generic module include: Inner(Y) -> Outer(Y)
module OuterGen(X)
  macro included
    {% puts "@gen_outer_#{@type} X=#{X}" %}
  end
end

module InnerGen(Y)
  include OuterGen(Y)

  macro included
    {% puts "@gen_inner_#{@type} Y=#{Y}|X=#{X}" %}
    def inner_val : {{ X }}; raise ""; end
  end
end

class TransitiveUser
  include InnerGen(Bool)
  {% puts "@gen_trans_body Y=#{Y}|X=#{X}" %}
end

# Multiple generic modules with the same type parameter name (last included wins)
module FirstT(T)
  macro included
    {% puts "@gen_multi_1 #{T}" %}
  end
end

module SecondT(T)
  macro included
    {% puts "@gen_multi_2 #{T}" %}
  end
end

class MultiTUser
  include FirstT(Int32)
  include SecondT(String)
  {% puts "@gen_multi_body #{T}" %}
end

# Generic includer forwarding its own unbound type parameter U
module ForwardMod(T)
  macro included
    {% puts "@gen_fwd_#{@type.name(generic_args: false)} T=#{T}" %}
  end
end

class ForwardBox(U)
  include ForwardMod(U)
end

# Generic superclass macro inherited
class GenBase(T)
  macro inherited
    {% puts "@gen_inh_#{@type} T=#{T}" %}
    def base_t : {{ T }}; raise ""; end
  end
end

class GenSub < GenBase(Float64)
  {% puts "@gen_inh_body #{T}" %}
end
