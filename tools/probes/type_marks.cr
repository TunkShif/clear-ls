# Types of `__t(expr)` marker arguments in FILEs as clear-ls infers them,
# printed like the compiler prints types (`@LINE Type`), for diffing with
# the output of the `__t` macro in tools/fixtures/book/src/h.cr:
#
#   bin/probes/type_marks ROOT FILE...       (STDLIB_FACTS=1: with the
#                                            stdlib's compiler facts)
#   crystal build --no-codegen FILE    # prints the compiler's `@LINE Type`
#
# Unknown prints `?`. One line per marker (the compiler prints one per
# instantiation of the enclosing def).
require "../../src/clear_ls"
require "./support/type_names"
include ClearLS

root = ARGV[0]
proj = Workspace::Project.detect(root)
vfs = VFS.new
idx = Workspace::Index.new(proj, vfs)
::Log.setup(:error)
idx.load
# STDLIB_FACTS=1: with the stdlib's compiler facts.
if ENV["STDLIB_FACTS"]?
  idx.stdlib_facts = Compiler::StdlibExport.new(ENV["CRYSTAL"]? || "crystal", proj.stdlib_dir.not_nil!).run || abort "stdlib facts export failed"
end
# One Typing per program view (a stdlib file outside the project's
# require closure is a program of its own).
typings = {} of UInt64 => IDE::Typing
typing_for = ->(f : FileId) { m = idx.def_map_for(f); typings[m.object_id] ||= IDE::Typing.new(m, vfs) }

ARGV[1..].each do |path|
  path = File.expand_path(path)
  state = vfs.load(VFS.uri_for(path)).not_nil!
  typing = typing_for.call(state.id)
  table = typing.table
  map = typing.def_map
  bodies = IDE::Bodies.new(state)
  marks = [] of Syntax::Node
  state.tree.root.walk do |n|
    marks << n if n.kind.call? && n.field_text(Syntax::Field::Method) == "__t"
    true
  end
  marks.each do |n|
    line = state.text.byte_slice(0, n.start_byte).count('\n') + 1
    ty = "?"
    if hit = typing.infer_at(state, bodies, n.start_byte)
      body, inf = hit
      call = body.exprs.find { |e| e.kind.call? && e.name == "__t" && e.range.start == n.start_byte }
      if call && (arg = call.children[0]?)
        ty = cname(table, map, inf.type_of(arg))
      end
    end
    puts "@#{line} #{ty}"
  end
end
