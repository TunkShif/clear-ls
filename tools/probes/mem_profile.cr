# Isolated per-component memory attribution probe.
#
#   bin/probes/mem_profile [ROOT] [INFER_FILES] [VFS_FILES]
#
# Runs GC.collect + Memory.trim after each step and prints cumulative and
# delta MB for OS RSS/footprint, Boehm GC heap/live, libc malloc uordblks,
# and live Syntax::Tree count.
#
# `CACHE=1` loads the persistent cache packs (Step 1) and uses them in Index#load.
require "../../src/clear_ls"

include ClearLS

root = File.expand_path(ARGV[0]? || Dir.current)
infer_limit = (ARGV[1]? || "10").to_i
vfs_limit = (ARGV[2]? || "50").to_i
use_cache = ENV["CACHE"]? != "0"

private def mb(bytes : Int64) : Float64
  (bytes.to_f64 / (1024 * 1024)).round(2)
end

private def os_bytes(s) : Int64
  {% if flag?(:darwin) %}
    s[:phys_footprint_bytes]
  {% else %}
    s[:rss_bytes]
  {% end %}
end

private def libc_used(s) : Int64
  {% if flag?(:linux) && flag?(:gnu) %}
    s[:uordblks]
  {% elsif flag?(:darwin) %}
    s[:size_in_use]
  {% else %}
    0_i64
  {% end %}
end

private def measure(label : String, prev_os : Int64, prev_gc : Int64, prev_libc : Int64, note : String = "")
  GC.collect
  GC.collect
  ClearLS::Memory.trim
  os_s = ClearLS::Memory.os_stats
  gc_s = ClearLS::Memory.gc_stats
  libc_s = ClearLS::Memory.libc_stats
  cur_os = os_bytes(os_s)
  cur_gc = gc_s[:live_bytes]
  cur_libc = libc_used(libc_s)
  trees = Syntax::Tree.live_count
  printf "%-22s OS=%6.1f (%+6.1f)  GC_hp=%6.1f  GC_lv=%6.1f (%+6.1f)  C_use=%6.1f (%+6.1f)  trees=%4d  %s\n",
    label,
    mb(cur_os), mb(cur_os - prev_os),
    mb(gc_s[:heap_size]),
    mb(cur_gc), mb(cur_gc - prev_gc),
    mb(cur_libc), mb(cur_libc - prev_libc),
    trees,
    note
  {cur_os, cur_gc, cur_libc}
end

puts "=== mem_profile: root=#{root} cache=#{use_cache} infer_files=#{infer_limit} vfs_files=#{vfs_limit} ==="
cur_os, cur_gc, cur_libc = measure("baseline", 0_i64, 0_i64, 0_i64)

project = Workspace::Project.detect(root)
vfs = VFS.new
idx = Workspace::Index.new(project, vfs)

if use_cache
  store = Cache::Store.new(Cache::Store.default_dir, project.stdlib_dir, project.crystal_version, root)
  local_key = "#{project.crystal_version || "unknown"} #{project.target_triple} #{project.crystal_path.join(':')}"
  local = Cache::Local.new(root, local_key)
  idx.store = store
  idx.local = local
  ss = store.memory_stats
  ls = local.memory_stats
  pack_mb = mb(ss[:packs_bytes] + ss[:expansion_packs_bytes] + ls[:items_pack_bytes] + ls[:dirs_pack_bytes])
  cur_os, cur_gc, cur_libc = measure("cache_packs", cur_os, cur_gc, cur_libc,
    "packs=#{ss[:packs_count]} pack_buf=#{pack_mb}MB")
end

idx.load
cur_os, cur_gc, cur_libc = measure("index_load", cur_os, cur_gc, cur_libc,
  "entries=#{idx.size}")

proj_map = idx.def_map
pm = proj_map.memory_stats
cur_os, cur_gc, cur_libc = measure("def_map:project", cur_os, cur_gc, cur_libc,
  "types=#{pm[:types]} sites=#{pm[:member_sites]} exps=#{pm[:expansions]}")

# Find one spec file, up to 5 standalone file-view files, and one library file
# outside the project closure.
spec_id : FileId? = nil
file_ids = [] of FileId
lib_id : FileId? = nil
src_paths = [] of String

idx.each_entry do |id, entry|
  path = entry.path
  if !idx.library_file?(id) && path.starts_with?(File.join(root, "src") + "/")
    src_paths << path
  end
  if spec_id.nil? && !idx.library_file?(id) && path.ends_with?("_spec.cr")
    spec_id = id
  end
  if lib_id.nil? && idx.library_file?(id)
    # Check if outside project view by path heuristic (e.g. spec/ or xml/ or http/)
    if path.includes?("/spec/")
      lib_id = id
    end
  end
  if file_ids.size < 5 && !idx.library_file?(id) && !path.ends_with?("_spec.cr") &&
     !path.starts_with?(File.join(root, "src") + "/") && path.starts_with?(root + "/")
    file_ids << id
  end
end

if sid = spec_id
  sm = idx.def_map_for(sid).memory_stats
  cur_os, cur_gc, cur_libc = measure("def_map:spec", cur_os, cur_gc, cur_libc,
    "types=#{sm[:types]} sites=#{sm[:member_sites]} views=#{idx.view_stats}")
end

unless file_ids.empty?
  file_ids.each { |fid| idx.def_map_for(fid) }
  cur_os, cur_gc, cur_libc = measure("def_map:files(#{file_ids.size})", cur_os, cur_gc, cur_libc,
    "views=#{idx.view_stats}")
end

if lid = lib_id
  lm = idx.def_map_for(lid).memory_stats
  cur_os, cur_gc, cur_libc = measure("def_map:library", cur_os, cur_gc, cur_libc,
    "types=#{lm[:types]} sites=#{lm[:member_sites]} views=#{idx.view_stats}")
end

# Measure IDE::Typing + Bodies + Infer retention over N largest src files.
src_paths.sort_by! { |p| -(File.info?(p).try(&.size) || 0_i64) }
typing = IDE::Typing.new(proj_map, vfs, project.crystal_version)
body_cache = IDE::BodyCache.new
inferred_bodies = 0
src_paths.first(infer_limit).each do |p|
  state = vfs.open(VFS.uri_for(p), File.read(p), 1_i64)
  bodies = body_cache.for(state)
  typing.infer_body(state, bodies.file_body)
  inferred_bodies += 1
  state.tree.walk_code do |n|
    if n.kind.method_def?
      if b = bodies.at(n.start_byte + 1)
        typing.infer_body(state, b)
        inferred_bodies += 1
      end
    end
    true
  end
end
ts = typing.memory_stats
cur_os, cur_gc, cur_libc = measure("typing+infer(#{infer_limit}f)", cur_os, cur_gc, cur_libc,
  "bodies=#{inferred_bodies} results=#{ts[:results_total]} summaries=#{ts[:summaries_cached]} ty=#{ts[:type_table_size]}")

# Measure VFS#load native + GC cost on a fresh VFS.
vfs2 = VFS.new
loaded = 0
src_paths.first(vfs_limit).each do |p|
  if vfs2.load(VFS.uri_for(p))
    loaded += 1
  end
end
vs2 = vfs2.memory_stats
cur_os, cur_gc, cur_libc = measure("vfs_load(#{loaded}f)", cur_os, cur_gc, cur_libc,
  "text=#{mb(vs2[:text_bytes])}MB disk=#{vs2[:disk_cache]}")

# Keep objects alive until the last measurement completes.
_ = {idx, typing, body_cache, vfs, vfs2}
