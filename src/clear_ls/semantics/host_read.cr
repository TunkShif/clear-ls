require "../syntax/tree"

module ClearLS::Semantics
  # Recorded reflection dependency captured while expanding a declaration
  # macro through `DeclHost`. Used to validate cached expansions against a
  # subsequent (or later-stage) `DefMap`.
  abstract struct HostRead
    abstract def matches?(
      def_map : DefMap,
      flags : Set(String),
      crystal_version : String?,
      node_loader : Site -> Syntax::Node?,
    ) : Bool

    # The question this read asked (`flag?(:x)`, a path in a scope, a
    # TypeNode query with its argument), without the answer.
    abstract def question : String

    # Digest of the answer the host gave.
    abstract def answer : UInt64
  end
end
