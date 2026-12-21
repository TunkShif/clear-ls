# Declaration-as-argument forms (Def, AbstractDef, VisibilityModifier, ClassDef, etc.).

# CASE:decl_def_simple
ast_shape decl_def_simple, def foo
  1
end

# CASE:decl_def_full
ast_shape decl_def_full, def full_fn(a : Int32, ext internal : String = "hi", *rest, kw : Bool = true, **opts, &blk : Int32 -> String) : Bool
  a > 0
end

# CASE:decl_def_self
ast_shape decl_def_self, def self.create(x : Int32) : Nil
  nil
end

# CASE:decl_def_abstract
ast_shape decl_def_abstract, abstract def compute(x : Int32) : String

# CASE:decl_def_private
ast_shape decl_def_private, private def secret(x : Int32) : Int32
  x + 1
end

# CASE:decl_def_protected
ast_shape decl_def_protected, protected def helper : Nil
  nil
end

# CASE:decl_def_forall
ast_shape decl_def_forall, def identity(x : T) : T forall T
  x
end

# CASE:decl_def_yield
ast_shape decl_def_yield, def each_item
  yield 1
end

# CASE:decl_def_paren
ast_shape(decl_def_paren, def paren_fn(x : Int32) : Int32
  x * 2
end)

# CASE:decl_def_empty_body
ast_shape decl_def_empty_body, def noop
end

# CASE:decl_class
ast_shape decl_class, class SampleClass
end

# CASE:decl_struct
ast_shape decl_struct, struct SampleStruct
end

# CASE:decl_module
ast_shape decl_module, module SampleMod
end

# CASE:decl_enum
ast_shape decl_enum, enum SampleColor
  Red
  Green
end

# CASE:decl_alias
ast_shape decl_alias, alias SampleAlias = Int32 | String

# CASE:decl_include
ast_shape decl_include, include Enumerable(Int32)

# CASE:decl_extend
ast_shape decl_extend, extend Comparable(Int32)
