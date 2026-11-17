# Every local / block arg as `file:line name type` (`?` = unknown), for
# regression diffs across commits (see tools/types_diff.py). Def bodies
# and, with FILE_BODIES=1, file-level code (scripts, specs).
#
#   bin/probes/types_dump ROOT PREFIX > out.txt
#
# With STDLIB_FACTS=1, the stdlib's compiler facts are exported first and
# applied (Phase 20).
#
# Build the old revision in a `git worktree`, never with
# `git checkout REV -- src` (it overwrites uncommitted work).
require "../../src/clear_ls"
root = ARGV[0]
proj = ClearLS::Workspace::Project.detect(root)
vfs = ClearLS::VFS.new
idx = ClearLS::Workspace::Index.new(proj, vfs)
::Log.setup(:error)
idx.load
if ENV["STDLIB_FACTS"]?
  export = ClearLS::Compiler::StdlibExport.new(ENV["CRYSTAL"]? || "crystal", proj.stdlib_dir.not_nil!)
  idx.stdlib_facts = export.run || abort "stdlib facts export failed"
  t = Time.measure { idx.def_map }
  STDERR.puts "stdlib facts: #{idx.stdlib_facts.methods.size} methods, #{idx.fact_members} members applied, first DefMap #{t.total_milliseconds.round} ms"
end
# One Typing per program view (a stdlib file outside the project's
# require closure is a program of its own).
typings = {} of UInt64 => ClearLS::IDE::Typing
typing_for = ->(f : ClearLS::FileId) { m = idx.def_map_for(f); typings[m.object_id] ||= ClearLS::IDE::Typing.new(m, vfs) }
files = [] of String
idx.each_entry { |id, e| files << e.path if e.path.starts_with?(ARGV[1]) }
files.sort.each do |path|
  state = vfs.load(ClearLS::VFS.uri_for(path)).not_nil!
  typing = typing_for.call(state.id)
  bodies = ClearLS::IDE::Bodies.new(state)
  starts = [] of UInt32
  state.tree.walk_code { |n| starts << n.start_byte + 1 if n.kind.method_def?; true }
  starts.unshift(0_u32) if ENV["FILE_BODIES"]?
  seen = Set(UInt32).new
  starts.each do |s|
    body, inf = typing.infer_at(state, bodies, s).not_nil!
    next unless seen.add?(body.range.start)
    body.bindings.each do |b|
      next unless b.kind.local? || b.kind.block_arg?
      line = state.text.byte_slice(0, b.name_range.start).count('\n') + 1
      puts "#{path.sub(ARGV[1], "")}:#{line} #{b.name} #{typing.table.to_s(inf.binding_type(b.id))}"
    end
  end
end
