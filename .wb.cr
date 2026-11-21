require "./src/clear_ls/syntax"
require "./src/clear_ls/items"
tree = ClearLS::Syntax::Parser.new.parse("def foo\nend\n")
items = ClearLS::Items::Lower.lower(tree)
puts "ok"
