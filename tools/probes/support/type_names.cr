# Shared by probes that print clear-ls types the way the compiler prints
# them (`type_marks`, `macro_sites`).
require "../../../src/clear_ls"

# Compiler spelling: `Tuple(A, B)`, `(A | B)` with sorted members,
# `Proc(A, R)`, `NamedTuple(x: A)`, `A.class`.
def cname(table : ClearLS::Types::TypeTable, map : ClearLS::Semantics::DefMap, id : ClearLS::Types::TyId, nested = false) : String
  t = table[id]
  case t.kind
  when .unknown?, .pending? then "?"
  when .no_return?          then "NoReturn"
  when .void?               then "Void"
  when .type_param?         then t.param.not_nil!
  when .named?
    name = map[t.def_id.not_nil!].full_name
    t.args.empty? ? name : "#{name}(#{t.args.map { |a| cname(table, map, a, true) }.join(", ")})"
  when .union?
    # Sorted, Nil last; parenthesised only at the top level.
    names = t.args.map { |a| cname(table, map, a, true) }.sort_by { |x| {x == "Nil" ? 1 : 0, x} }
    nested ? names.join(" | ") : "(#{names.join(" | ")})"
  when .tuple? then "Tuple(#{t.args.map { |a| cname(table, map, a, true) }.join(", ")})"
  when .named_tuple?
    keys = t.names.map { |n| n =~ /\A[a-z_]\w*\z/ ? n : n.inspect }
    "NamedTuple(#{keys.zip(t.args).map { |(n, a)| "#{n}: #{cname(table, map, a, true)}" }.join(", ")})"
  when .proc?
    # The return type is a union in parentheses (`Proc((Int32 | String))`).
    parts = t.args.map_with_index { |a, i| cname(table, map, a, i < t.args.size - 1) }
    "Proc(#{parts.join(", ")})"
  when .metaclass? then "#{cname(table, map, t.args[0])}.class"
  else                  "?"
  end
end
