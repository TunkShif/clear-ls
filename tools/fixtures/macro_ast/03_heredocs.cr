# Heredocs: plain, quoted, interpolated, dedented, empty, and nested in containers.

# CASE:hd_plain
ast_shape hd_plain, <<-EOF
  hello
  world
  EOF

# CASE:hd_quoted
ast_shape hd_quoted, <<-'EOF'
  hello #{not_interp}
  \n literal backslash
  EOF

# CASE:hd_interp
ast_shape hd_interp, <<-EOF
  hello #{name}
  count = #{1 + 2}
  EOF

# CASE:hd_blank_lines
ast_shape hd_blank_lines, <<-TEXT
    first

    second
  TEXT

# CASE:hd_empty
ast_shape hd_empty, <<-EMPTY
  EMPTY

# CASE:hd_escapes
ast_shape hd_escapes, <<-ESC
  tab:\there
  quote:"hi"
  ESC

# CASE:hd_in_array
ast_shape hd_in_array, [<<-A, <<-B]
  one
  A
  two
  B

# CASE:hd_in_ntuple
ast_shape hd_in_ntuple, {msg: <<-MSG, n: 1}
  body text
  MSG
