# Type reflection: @type, @top_level, predicates, hierarchy, members, metaclasses,
# annotations, parse_type, Path#resolve/resolve?, unions, and aliases.

annotation Meta
end

annotation Tag
end

module RefMod
  MOD_CONST = 100
  def mod_m; end
end

module ExtMod
  def ext_m; end
end

abstract class RefBase
  BASE_CONST = "base"
  def base_m; end
  def self.base_cls_m; end
end

@[Meta("demo", version: 2)]
@[Tag(:primary)]
class RefChild(T) < RefBase
  include RefMod
  extend ExtMod

  CHILD_CONST = 42
  alias NumAlias = Int32 | String

  @[Tag(:important)]
  def child_m(a : Int32); end

  def self.child_cls_m; end

  {% puts "@name_full #{@type.name}" %}
  {% puts "@name_short #{@type.name(generic_args: false)}" %}
  {% puts "@top_level #{@top_level.name}" %}
  {% puts "@preds class=#{@type.class?}|struct=#{@type.struct?}|mod=#{@type.module?}|abs=#{@type.abstract?}|priv=#{@type.private?}|uni=#{@type.union?}|nil=#{@type.nilable?}" %}
  {% puts "@base_abs #{RefBase.abstract?}" %}
  {% puts "@type_vars #{@type.type_vars.map(&.stringify).join(",")}|cls=#{@type.type_vars.first.class_name}" %}
  {% puts "@super #{@type.superclass}" %}
  {% puts "@ancestors #{@type.ancestors.map(&.name).join(",")}" %}
  {% puts "@sub_cmp lt=#{@type < RefBase}|le=#{@type <= RefBase}|eq=#{@type <= @type}|mod=#{@type < RefMod}|gt=#{RefBase > @type}|no=#{@type < String}" %}
  {% puts "@has_m own=#{@type.has_method?(:child_m)}|inh=#{@type.has_method?(:base_m)}|mod=#{@type.has_method?(:mod_m)}|miss=#{@type.has_method?(:nope)}" %}
  {% puts "@own_methods #{@type.methods.map(&.name).sort.join(",")}" %}
  {% puts "@cls_has own=#{@type.class.has_method?(:child_cls_m)}|inh=#{@type.class.has_method?(:base_cls_m)}|ext=#{@type.class.has_method?(:ext_m)}|inst=#{@type.class.has_method?(:child_m)}" %}
  {% puts "@meta_inst #{@type.class.instance == @type}" %}
  {% puts "@consts own=#{@type.has_constant?(:CHILD_CONST)}|inh=#{@type.has_constant?(:BASE_CONST)}|val=#{@type.constant(:CHILD_CONST)}|list=#{@type.constants.map(&.stringify).sort.join(",")}" %}
  {% puts "@ann_meta #{@type.annotation(Meta)[0]}:#{@type.annotation(Meta)[:version]}" %}
  {% puts "@ann_tag #{@type.annotations(Tag).size}:#{@type.annotation(Tag)[0]}" %}
  {% puts "@ann_method #{@type.methods.first.annotation(Tag)[0]}" %}
end

private struct PrivStruct
  def priv_m; end
  {% puts "@priv_struct struct=#{@type.struct?}|priv=#{@type.private?}" %}
end

enum Color
  Red
  Green
  Blue

  {% puts "@enum_info super=#{@type.superclass}|consts=#{@type.constants.map(&.stringify).join(",")}" %}
end

# Path#resolve, Path#resolve?, parse_type, unions, aliases
macro check_resolve(tag, path)
  {% puts "@resolve_#{tag.id} #{path.resolve?}" %}
end

check_resolve(ok, RefBase)
check_resolve(miss, NoSuchType)
{% puts "@parse_union #{parse_type("Int32 | String").resolve.union?}|#{parse_type("Int32 | String").resolve.union_types.map(&.name).join(",")}" %}
{% puts "@parse_nil #{parse_type("String?").resolve.nilable?}|#{parse_type("Int32").resolve.nilable?}" %}
{% puts "@parse_alias #{parse_type("RefChild::NumAlias").resolve.union?}|#{parse_type("RefChild::NumAlias").resolve.union_types.map(&.name).join(",")}" %}

macro finished
  {% puts "@includers #{RefMod.includers.map { |t| t.name(generic_args: false) }.join(",")}" %}
  {% puts "@subclasses #{RefBase.subclasses.map { |t| t.name(generic_args: false) }.join(",")}" %}
end
