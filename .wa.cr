require "./src/clear_ls/syntax"
tree = ClearLS::Syntax::Parser.new.parse("def foo\nend\n")
puts "ok"
puts tree.root.type
