require "./src/clear_ls/syntax"
require "./src/clear_ls/items"
src = "def foo(x : Int32)\n  x + 1\nend\n"
tree = ClearLS::Syntax::Parser.new.parse(src)
items = ClearLS::Items::Lower.lower(tree)
puts 1
puts items.items.size
puts tree.root.type
