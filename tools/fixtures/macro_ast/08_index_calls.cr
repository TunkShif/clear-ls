# Index-style macro calls (`AstIndex[...]`) and index Call AST nodes (`a[0]`, `a[0]?`, `a[0] = 1`).

# CASE:idx_macro_pos
AstIndex[idx_macro_pos, 1, "two", :three]

# CASE:idx_macro_named
AstIndex[idx_macro_named, 1, key: :val, if: 2, end: 3]

# CASE:idx_macro_nested
AstIndex[idx_macro_nested, [1, 2], {a: 3}, foo: bar(4)]

# CASE:idx_call_single
ast_shape idx_call_single, a[0]

# CASE:idx_call_multi
ast_shape idx_call_multi, a[1, 2]

# CASE:idx_call_nilable
ast_shape idx_call_nilable, a[0]?

# CASE:idx_call_assign
ast_shape idx_call_assign, a[0] = 1

# CASE:idx_call_assign_multi
ast_shape idx_call_assign_multi, a[0, 1] = "v"

# CASE:idx_call_chain
ast_shape idx_call_chain, foo.bar[0][1]

# CASE:idx_call_named
ast_shape idx_call_named, a[0, key: 1]
