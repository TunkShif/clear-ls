# Per-keystroke completion cost on one file: times `IDE::Completion#complete`
# at several positions of FILE after a `.`, inside defs.
#
#   bin/probes/completion_bench ROOT FILE [RUNS]
#
# e.g. bin/probes/completion_bench $PWD src/clear_ls/macros/methods.cr 20
require "../../src/clear_ls"

root = File.expand_path(ARGV[0]? || Dir.current)
file = File.expand_path(ARGV[1]? || "", root)
runs = (ARGV[2]? || "20").to_i

proj = ClearLS::Workspace::Project.detect(root)
vfs = ClearLS::VFS.new
idx = ClearLS::Workspace::Index.new(proj, vfs)
::Log.setup(:error)
idx.load
state = vfs.load(ClearLS::VFS.uri_for(file)).not_nil!
typing = ClearLS::IDE::Typing.new(idx.def_map_for(state.id), vfs)

# Cursor positions right after a `.` inside a def body: the `x.` case the
# client asks for on every keystroke.
defs = [] of ClearLS::TextRange
state.tree.walk_code do |n|
  defs << n.range if n.kind.method_def?
  true
end
positions = [] of UInt32
defs.each do |r|
  i = r.start
  while i < r.end
    if state.text.byte_at(i).chr == '.' && i + 1 < state.text.bytesize
      positions << (i + 1).to_u32
    end
    i += 1
  end
end
positions = positions.first(12)
abort "no `.` positions inside defs in #{file}" if positions.empty?

# Warm the summary caches so the numbers are steady-state (as when typing).
positions.each do |p|
  ClearLS::IDE::Completion.new(state, idx, typing).complete(p)
end

samples = [] of Float64
counts = [] of Int32
runs.times do
  t = Time.measure do
    positions.each do |p|
      items = ClearLS::IDE::Completion.new(state, idx, typing).complete(p)
      counts << items.size
    end
  end
  samples << t.total_milliseconds / positions.size
end
samples.sort!
p50 = samples[samples.size // 2]
p95 = samples[(samples.size * 95 // 100).clamp(0, samples.size - 1)]
puts "file=#{File.basename(file)} first_completions=#{counts.first(5).inspect}"
puts "completion per keystroke over #{positions.size} positions: " \
     "p50=#{p50.round(2)}ms p95=#{p95.round(2)}ms max=#{samples.last.round(2)}ms"
