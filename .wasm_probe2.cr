require "./src/clear_ls/syntax"
require "./src/clear_ls/items"

src = "def foo(x : Int32)\n  x + 1\nend\n"
tree = ClearLS::Syntax::Parser.new.parse(src)
items = ClearLS::Items::Lower.lower(tree)
puts "parsed ok: #{items.items.size} items"
puts "root: #{tree.root.type}"
