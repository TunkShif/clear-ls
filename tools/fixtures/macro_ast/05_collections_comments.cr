# Comments inside collections, multiline macro calls, and typed empty collections.

# CASE:col_arr_comments
ast_shape col_arr_comments, [
  1, # first
  2, # second
  3, # trailing
]

# CASE:col_arr_node_comments
ast_shape col_arr_node_comments, [
  foo(1), # call one
  bar(2), # call two
]

# CASE:col_tup_comments
ast_shape col_tup_comments, {
  :a, # sym a
  "b", # str b
}

# CASE:col_hash_comments
ast_shape col_hash_comments, {
  :a => 1, # entry a
  "b" => 2, # entry b
}

# CASE:col_ntup_comments
ast_shape col_ntup_comments, {
  a: 1, # key a
  b: "two", # key b
  "c d": 3, # quoted key
}

# CASE:col_call_multiline_comments
ast_named(
  col_call_multiline_comments,
  # leading comment
  alpha: 1, # inline comment
  beta: [
    10, # nested comment
    20,
  ],
)

# CASE:col_arr_empty_of
ast_shape col_arr_empty_of, [] of Int32

# CASE:col_arr_of_generic
ast_shape col_arr_of_generic, [] of Hash(String, Int32)

# CASE:col_hash_empty_of
ast_shape col_hash_empty_of, {} of String => Int32

# CASE:col_hash_nonempty_of
ast_shape col_hash_nonempty_of, {:a => 1} of Symbol => Int32

# CASE:col_nested
ast_shape col_nested, {a: [1, {2, 3}], b: {:k => "v"}}

# CASE:col_nested_tuple_brace
ast_shape col_nested_tuple_brace, { {1, 2}, {3, 4} }

# CASE:col_nested_hash_brace
ast_shape col_nested_hash_brace, { {1, 2} => "pair" }

# CASE:col_arr_elem_inline_comment
ast_shape col_arr_elem_inline_comment, [
  if true # inside if
    1
  else
    2
  end, # after end
  3,
]
