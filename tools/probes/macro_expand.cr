# Expansion of the macro call at FILE:LINE:COL (1-based), via the macro
# evaluator: resolves the call through inference, finds the `macro_def` in
# the resolved file and expands it. Prints the expansion text, or
# `fail: <message> at <file>:<line>:<col>`.
#
#   bin/probes/macro_expand ROOT FILE LINE COL
require "../../src/clear_ls"
include ClearLS

root, path = ARGV[0], ARGV[1]
line, col = ARGV[2].to_i - 1, ARGV[3].to_i - 1

proj = Workspace::Project.detect(root)
vfs = VFS.new
idx = Workspace::Index.new(proj, vfs)
::Log.setup(:error)
idx.load

path = File.expand_path(path)
state = vfs.load(VFS.uri_for(path)).not_nil!
map = idx.def_map_for(state.id)
typing = IDE::Typing.new(map, vfs, proj.crystal_version)
bodies = IDE::Bodies.new(state)

offset = state.line_index.offset(LineCol.new(line.to_u32, col.to_u32), PositionEncoding::UTF8)

# Innermost call-ish node at the position.
call_node : Syntax::Node? = nil
state.tree.root.walk do |n|
  if n.range.covers?(TextRange.new(offset, offset))
    candidate = if n.kind.call? || n.kind.index_call?
                  true
                elsif n.kind.identifier?
                  # bare `m` call; not a method name inside a larger call
                  parent = n.parent
                  !(parent.try(&.kind.call?) || parent.try(&.kind.index_call?))
                else
                  false
                end
    if candidate && (call_node.nil? || n.range.size < call_node.not_nil!.range.size)
      call_node = n
    end
  end
  true
end
abort "no call at #{path}:#{line + 1}:#{col + 1}" unless call_node

hit = typing.infer_at(state, bodies, call_node.start_byte) || abort "no body at position"
body, inf = hit

expr = body.exprs.select { |e| e.kind.call? && e.range.covers?(call_node.range) }
  .min_by?(&.range.size) || abort "no call expr for #{call_node.text}"

site = inf.resolutions[expr.id]?.try(&.matches).try(&.find { |m| m.site.item.kind.macro? }).try(&.site) ||
       abort "no macro resolution at #{path}:#{line + 1}:#{col + 1}"

mstate = vfs.load(vfs.uri(site.file)) || abort "cannot load macro file"
macro_def : Syntax::Node? = nil
mstate.tree.root.walk do |n|
  macro_def = n if n.kind.macro_def? && n.range.start == site.item.range.start
  true
end
abort "no macro_def at #{vfs.uri(site.file)}:#{site.item.range.start}" unless macro_def

class ProbeHost < Macros::Host
  def initialize(@locals : Set(String), @flags : Set(String), @version : String?)
  end

  def local?(name : String) : Bool
    @locals.includes?(name)
  end

  def flag?(name : String) : Bool?
    @flags.includes?(name)
  end

  def crystal_version : String?
    @version
  end
end

locals = body.visible_bindings(call_node.start_byte).map(&.name).to_set
r = Macros::Expander.new(ProbeHost.new(locals, map.flags, proj.crystal_version)).expand(macro_def, call_node, path)
if text = r.text
  puts text
else
  f = r.failure.not_nil!
  src = f.in_caller ? state : mstate
  pos = f.range.try { |rg| src.line_index.point(rg.start) }
  at = pos ? "#{pos.line + 1}:#{pos.column + 1}" : "?:?"
  puts "fail: #{f.message} at #{VFS.path_for(vfs.uri(src.id))}:#{at}"
end
