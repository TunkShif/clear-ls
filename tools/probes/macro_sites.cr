# clear-ls side of tools/macro_diff (issue #25, stage 4): for each macro
# call site on stdin, the macro evaluator's expansion and the call's
# inferred type.
#
#   bin/probes/macro_sites ROOT < sites.jsonl
#
# Input lines {"id", "path", "line", "col"} (1-based; col = column of the
# method name, of `[` for `Di[...]`). Output, one line per site:
#   {"id", "status", "expansion", "failure", "type"}
# status: `ok` (expanded), `fail` (evaluator failed; `failure` says why),
# `crash` (clear-ls raised; `failure` has the exception), or a reason the
# call was not expanded: `no-call`, `no-body`, `no-expr`,
# `no-macro` (inference did not resolve the call to a macro), `no-scope`
# (unknown receiver type). `type` is printed like the compiler (`?` for
# unknown), also when the call was not expanded.
require "json"
require "../../src/clear_ls"
require "./support/type_names"
include ClearLS

root = ARGV[0]? || abort "usage: macro_sites ROOT < sites.jsonl"
::Log.setup(:error)
proj = Workspace::Project.detect(root)
vfs = VFS.new
idx = Workspace::Index.new(proj, vfs)
idx.load

typings = {} of UInt64 => IDE::Typing
typing_for = ->(f : FileId) { m = idx.def_map_for(f); typings[m.object_id] ||= IDE::Typing.new(m, vfs, proj.crystal_version) }
bodies_for = {} of FileId => IDE::Bodies

# Innermost call node at *offset*: `call`, `index_call`, or a bare
# identifier that is not the method name of a larger call.
def call_at(state : FileState, offset : UInt32) : Syntax::Node?
  found : Syntax::Node? = nil
  state.tree.root.walk do |n|
    next false unless n.range.covers?(TextRange.new(offset, offset))
    candidate = if n.kind.call? || n.kind.index_call?
                  true
                elsif n.kind.identifier?
                  parent = n.parent
                  !(parent.try(&.kind.call?) || parent.try(&.kind.index_call?))
                else
                  false
                end
    found = n if candidate && (found.nil? || n.range.size < found.not_nil!.range.size)
    true
  end
  found
end

def emit(id : JSON::Any, status : String, type = "?", expansion : String? = nil, failure : String? = nil)
  puts({id: id, status: status, expansion: expansion, failure: failure, type: type}.to_json)
  STDOUT.flush
end

def site(s : JSON::Any, vfs, typing_for, bodies_for) : Nil
  id = s["id"]
  path = File.expand_path(s["path"].as_s)
  state = vfs.load(VFS.uri_for(path)) || return emit(id, "no-call", failure: "file not loaded")
  typing = typing_for.call(state.id)
  bodies = bodies_for[state.id] ||= IDE::Bodies.new(state)
  offset = state.line_index.offset(LineCol.new((s["line"].as_i - 1).to_u32, (s["col"].as_i - 1).to_u32), PositionEncoding::UTF8)
  node = call_at(state, offset) || return emit(id, "no-call")
  body, inf = typing.infer_at(state, bodies, node.start_byte) || return emit(id, "no-body")
  expr = body.exprs.select { |e| e.kind.call? && e.range.covers?(node.range) }.min_by?(&.range.size) ||
         return emit(id, "no-expr")
  type = cname(typing.table, typing.def_map, inf.type_of(expr.id))
  site = inf.resolutions[expr.id]?.try(&.matches).try(&.find { |m| m.site.item.kind.macro? }).try(&.site) ||
         return emit(id, "no-macro", type)
  scope = inf.expansion_scope(expr) || return emit(id, "no-scope", type)
  locals = body.visible_bindings(node.start_byte).map(&.name).to_set
  r = typing.expansion_result(site, node, state.id, locals, scope)
  if text = r.text
    emit(id, "ok", type, expansion: text)
  else
    f = r.failure.not_nil!
    src = f.in_caller ? state : (vfs.load(vfs.uri(site.file)) || state)
    pos = f.range.try { |rg| src.line_index.point(rg.start) }
    at = pos ? "#{VFS.path_for(vfs.uri(src.id))}:#{pos.line + 1}:#{pos.column + 1}" : "?"
    emit(id, "fail", type, failure: "#{f.message} at #{at}")
  end
end

# An exception at one site (a clear-ls bug) is reported as `crash` and
# the next sites still run.
STDIN.each_line do |l|
  s = JSON.parse(l)
  begin
    site(s, vfs, typing_for, bodies_for)
  rescue ex
    frame = ex.backtrace?.try(&.find(&.includes?("src/clear_ls/"))).try(&.sub(/.*src\/clear_ls\//, "")) || "?"
    emit(s["id"], "crash", failure: "#{ex.class}: #{ex.message} (#{frame})")
  end
end
