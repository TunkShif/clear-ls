require "./src/clear_ls/syntax"
require "./src/clear_ls/items"
require "./src/clear_ls/hir"
require "./src/clear_ls/flow"
require "./src/clear_ls/types"
require "./src/clear_ls/semantics/def_map"

def __clear_parse(text : UInt8*, len : Int32) : Int32
  src = String.new(Bytes.new(text, len, read_only: true))
  tree = ClearLS::Syntax::Parser.new.parse(src)
  ClearLS::Items::Lower.lower(tree).items.size
end
