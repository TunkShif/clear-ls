# Where one def's summary time goes: infers the def at FILE:LINE and
# reports how many summaries that took.
#
#   bin/probes/summary_blowup ROOT FILE LINE [REPEATS]
#
# e.g. bin/probes/summary_blowup $PWD src/clear_ls/macros/methods.cr 5
#
# `REPEATS=2` runs it twice in one process: the second run shows what a
# warm cache leaves.
require "../../src/clear_ls"
require "file_utils"

root = File.expand_path(ARGV[0]? || Dir.current)
file = File.expand_path(ARGV[1]? || "", root)
line = (ARGV[2]? || "1").to_i
repeats = (ARGV[3]? || "1").to_i

proj = ClearLS::Workspace::Project.detect(root)
vfs = ClearLS::VFS.new
idx = ClearLS::Workspace::Index.new(proj, vfs)
load = Time.measure { idx.load }
puts "index: #{idx.size} files in #{load.total_seconds.round(2)}s"

state = vfs.load(ClearLS::VFS.uri_for(file)).not_nil!
map = idx.def_map_for(state.id)
typing = ClearLS::IDE::Typing.new(map, vfs)
bodies = ClearLS::IDE::Bodies.new(state)

# First byte of the def whose name is on *line* (1-based), via the tree.
offset = nil.as(UInt32?)
state.tree.walk_code do |n|
  next true unless n.kind.method_def?
  if state.line_index.point(n.start_byte).line.to_i + 1 == line
    offset = n.start_byte.to_u32
    next false
  end
  true
end
abort "no def starts on line #{line} of #{file}" unless offset

s = typing.summaries
before = {s.computed, s.hits, s.uncached}

repeats.times do |i|
  t = Time.measure { typing.infer_at(state, bodies, offset.not_nil! + 1) }
  puts "run #{i + 1}: #{t.total_milliseconds.round(1)}ms " \
       "computed=#{s.computed} hits=#{s.hits} uncached=#{s.uncached} cached=#{s.size} " \
       "invalidated=#{s.invalidated} cut_hits=#{s.cut_hits} cut_stored=#{s.cut_stored}"
  if i == 0
    puts "  delta: computed=+#{s.computed - before[0]} hits=+#{s.hits - before[1]} uncached=+#{s.uncached - before[2]}"
  end
end
