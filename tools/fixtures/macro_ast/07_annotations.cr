# Annotations as AST nodes (Annotation#name, #args, #named_args, #[]).

# CASE:ann_bare
ast_shape ann_bare, @[MyAnn]

# CASE:ann_pos_args
ast_shape ann_pos_args, @[MyAnn(1, "two", :three)]

# CASE:ann_named_args
ast_shape ann_named_args, @[MyAnn(key: :val, flag: true)]

# CASE:ann_mixed_args
ast_shape ann_mixed_args, @[MyAnn(1, "two", key: :val, if: 3)]

# CASE:ann_namespaced
ast_shape ann_namespaced, @[Foo::Bar::Baz(42, name: "x")]

# CASE:ann_nested_vals
ast_shape ann_nested_vals, @[MyAnn([1, 2], opts: {a: 1, "b c": 2})]

# CASE:ann_empty_parens
ast_shape ann_empty_parens, @[MyAnn()]
