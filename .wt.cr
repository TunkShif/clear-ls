require "tree_sitter"
t = Pointer(Void).null.as(LibTreeSitter::TSTree)
n = LibTreeSitter.ts_tree_root_node(t)
puts n.start_byte
