module ClearLS::Types
  # The nominal type a structural type is an instance of (`{Int32}` is a
  # `Tuple`, `{x: 1}` a `NamedTuple`, `->R` a `Proc`); nil for the other
  # kinds.
  def self.structural_def(map : Semantics::DefMap, t : Ty) : Semantics::TypeId?
    case t.kind
    when .tuple?       then map.lookup_path("::Tuple")
    when .named_tuple? then map.lookup_path("::NamedTuple")
    when .proc?        then map.lookup_path("::Proc")
    end
  end
end
