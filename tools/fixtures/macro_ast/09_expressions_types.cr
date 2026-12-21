# Broad CST <-> AST shape coverage: literals, types, calls, operators, control flow.

# Numbers
# CASE:lit_int_dec
ast_shape lit_int_dec, 42
# CASE:lit_int_hex
ast_shape lit_int_hex, 0xff
# CASE:lit_int_bin
ast_shape lit_int_bin, 0b1010
# CASE:lit_int_oct
ast_shape lit_int_oct, 0o755
# CASE:lit_int_suffix
ast_shape lit_int_suffix, 1_000_i64
# CASE:lit_float
ast_shape lit_float, 3.14_f32
# CASE:lit_neg_int
ast_shape lit_neg_int, -7

# Strings, chars, symbols, bools, nil, regex
# CASE:lit_str_plain
ast_shape lit_str_plain, "hello\nworld"
# CASE:lit_str_unicode
ast_shape lit_str_unicode, "caf\u{00e9}"
# CASE:lit_str_interp
ast_shape lit_str_interp, "a #{x} b #{1 + 2}"
# CASE:lit_str_chained
ast_shape lit_str_chained, "foo" \
  "bar"
# CASE:lit_str_chained_interp
ast_shape lit_str_chained_interp, "foo #{x}" \
  "bar"
# CASE:lit_char
ast_shape lit_char, 'a'
# CASE:lit_char_esc
ast_shape lit_char_esc, '\n'
# CASE:lit_sym_plain
ast_shape lit_sym_plain, :foo_bar
# CASE:lit_sym_quoted
ast_shape lit_sym_quoted, :"foo bar"
# CASE:lit_sym_pred
ast_shape lit_sym_pred, :empty?
# CASE:lit_sym_op
ast_shape lit_sym_op, :+
# CASE:lit_true
ast_shape lit_true, true
# CASE:lit_false
ast_shape lit_false, false
# CASE:lit_nil
ast_shape lit_nil, nil
# CASE:lit_regex
ast_shape lit_regex, /foo\d+/im

# Ranges
# CASE:rng_incl
ast_shape rng_incl, 1..5
# CASE:rng_excl
ast_shape rng_excl, 1...5
# CASE:rng_open_end
ast_shape rng_open_end, 1..
# CASE:rng_open_beg
ast_shape rng_open_beg, ..5

# Types (via ast_type -> TypeDeclaration#type)
# CASE:type_path
ast_type type_path, x : Foo::Bar
# CASE:type_path_global
ast_type type_path_global, x : ::Foo::Bar
# CASE:type_generic
ast_type type_generic, x : Hash(String, Array(Int32))
# CASE:type_pointer
ast_type type_pointer, x : UInt8*
# CASE:type_union
ast_type type_union, x : Int32 | String | Bool
# CASE:type_nilable
ast_type type_nilable, x : String?
# CASE:type_nilable_path
ast_type type_nilable_path, x : Foo::Bar?
# CASE:type_metaclass
ast_type type_metaclass, x : Int32.class
# CASE:type_proc
ast_type(type_proc, x : Int32 -> Bool)
# CASE:type_proc_noarg
ast_type(type_proc_noarg, x : -> Nil)
# CASE:type_self
ast_type type_self, x : self

# Type declarations & uninitialized
# CASE:tdecl_simple
ast_shape tdecl_simple, x : Int32
# CASE:tdecl_with_val
ast_shape tdecl_with_val, x : Int32 = 42
# CASE:tdecl_ivar
ast_shape tdecl_ivar, @name : String = "anon"
# CASE:tdecl_uninit
ast_shape tdecl_uninit, x = uninitialized Int32

# Calls, operators, blocks
# CASE:call_bare
ast_shape call_bare, foo
# CASE:call_args
ast_shape call_args, foo(1, "a")
# CASE:call_named
ast_shape call_named, foo(1, a: 2, b: "c")
# CASE:call_recv
ast_shape call_recv, obj.method(1)
# CASE:call_global
ast_shape call_global, ::puts("hi")
# CASE:call_binop
ast_shape call_binop, a + b
# CASE:call_block
ast_shape call_block, items.map { |x, *rest| x + 1 }
# CASE:call_short_block
ast_shape call_short_block, items.map(&.to_s)
# CASE:macro_block
ast_block macro_block, 1, 2 do |x, *rest|
  x + 1
end

# Logical, unary, assign, control flow
# CASE:op_and
ast_shape op_and, a && b
# CASE:op_or
ast_shape op_or, a || b
# CASE:op_not
ast_shape op_not, !a
# CASE:op_assign
ast_shape op_assign, x = 1
# CASE:op_assign_ivar
ast_shape op_assign_ivar, @x = 2
# CASE:op_if
ast_shape op_if, if a; b; else; c; end
# CASE:op_unless
ast_shape op_unless, unless a; b; end
# CASE:op_ternary
ast_shape op_ternary, a ? b : c
# CASE:op_while
ast_shape op_while, while cond; step; end
# CASE:op_until
ast_shape op_until, until done; step; end
# CASE:op_case
ast_shape op_case, case x; when 1; :one; else; :other; end
# CASE:op_yield
ast_shape op_yield, yield 1, 2
# CASE:op_typeof
ast_shape op_typeof, typeof(1, "a")
# CASE:op_sizeof
ast_shape op_sizeof, sizeof(Int32)
# CASE:op_isizeof
ast_shape op_isizeof, instance_sizeof(Foo)
# CASE:op_alignof
ast_shape op_alignof, alignof(Int32)
# CASE:op_ialignof
ast_shape op_ialignof, instance_alignof(Foo)
# CASE:op_pointerof
ast_shape op_pointerof, pointerof(x)
# CASE:op_out
ast_shape op_out, out x
# CASE:op_offsetof
ast_shape op_offsetof, offsetof(Foo, @a)
# CASE:op_cast
ast_shape op_cast, x.as(Int32)
# CASE:op_nilable_cast
ast_shape op_nilable_cast, x.as?(Int32)
# CASE:op_is_a
ast_shape op_is_a, x.is_a?(Int32)
# CASE:op_responds_to
ast_shape op_responds_to, x.responds_to?(:foo)
# CASE:op_proc_lit
ast_shape op_proc_lit, ->(x : Int32) { x + 1 }
# CASE:op_proc_ptr
ast_shape op_proc_ptr, ->foo(Int32)
# CASE:op_exc_handler
ast_shape op_exc_handler, begin; a; rescue e : Exception; b; else; c; ensure; d; end
# CASE:op_begin_single
ast_shape op_begin_single, begin; 1; end
# CASE:op_paren_expr
ast_shape op_paren_expr, (1 + 2)
# CASE:op_return_in_begin
ast_shape op_return_in_begin, begin; return 1; end
# CASE:op_break_in_begin
ast_shape op_break_in_begin, begin; break 2; end
# CASE:op_next_in_begin
ast_shape op_next_in_begin, begin; next 3; end

# Vars & special nodes
# CASE:var_ivar
ast_shape var_ivar, @foo
# CASE:var_cvar
ast_shape var_cvar, @@bar
# CASE:var_global
ast_shape var_global, $~
# CASE:var_self
ast_shape var_self, self
# CASE:var_underscore
ast_shape var_underscore, _
