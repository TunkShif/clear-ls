# Percent literals: %i, %w, %q, %Q, %r, %() with various delimiters and escapes.

# %i symbol arrays
# CASE:pct_i_paren
ast_shape pct_i_paren, %i(foo bar baz)
# CASE:pct_i_bracket
ast_shape pct_i_bracket, %i[alpha beta]
# CASE:pct_i_brace
ast_shape pct_i_brace, %i{one two three}
# CASE:pct_i_angle
ast_shape pct_i_angle, %i<x y z>
# CASE:pct_i_empty
ast_shape pct_i_empty, %i()
# CASE:pct_i_special
ast_shape pct_i_special, %i(foo? bar! a_b)
# CASE:pct_i_escaped_space
ast_shape pct_i_escaped_space, %i(foo\ bar baz)
# CASE:pct_i_multiline
ast_shape pct_i_multiline, %i(
  first
  second
  third
)

# %w string arrays
# CASE:pct_w_paren
ast_shape pct_w_paren, %w(foo bar baz)
# CASE:pct_w_bracket
ast_shape pct_w_bracket, %w[alpha beta]
# CASE:pct_w_brace
ast_shape pct_w_brace, %w{one two}
# CASE:pct_w_angle
ast_shape pct_w_angle, %w<a b c>
# CASE:pct_w_empty
ast_shape pct_w_empty, %w()
# CASE:pct_w_escaped_space
ast_shape pct_w_escaped_space, %w(hello\ world plain)
# CASE:pct_w_multiline
ast_shape pct_w_multiline, %w(
  line1
  line2
)

# %q raw non-interpolated strings
# CASE:pct_q_plain
ast_shape pct_q_plain, %q(hello world)
# CASE:pct_q_no_interp
ast_shape pct_q_no_interp, %q(hello #{name} \n raw)
# CASE:pct_q_bracket
ast_shape pct_q_bracket, %q[nested [ok] text]
# CASE:pct_q_brace
ast_shape pct_q_brace, %q{curly "quotes" here}
# CASE:pct_q_empty
ast_shape pct_q_empty, %q()

# %Q interpolated strings
# CASE:pct_Q_plain
ast_shape pct_Q_plain, %Q(hello\nworld)
# CASE:pct_Q_interp
ast_shape pct_Q_interp, %Q(hello #{name}!)
# CASE:pct_Q_bracket
ast_shape pct_Q_bracket, %Q[value=#{1 + 2}]
# CASE:pct_Q_empty
ast_shape pct_Q_empty, %Q()

# %() / %{} / %[] default string literals
# CASE:pct_str_paren
ast_shape pct_str_paren, %(hello "quoted" world)
# CASE:pct_str_interp
ast_shape pct_str_interp, %(hi #{user})
# CASE:pct_str_brace
ast_shape pct_str_brace, %{brace\tstring}

# %r regex literals
# CASE:pct_r_paren
ast_shape pct_r_paren, %r(foo/bar)
# CASE:pct_r_flags
ast_shape pct_r_flags, %r(foo/bar)im
# CASE:pct_r_brace
ast_shape pct_r_brace, %r{a\d+b}x
# CASE:pct_r_slash
ast_shape pct_r_slash, /foo\/bar/i
