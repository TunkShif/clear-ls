# Inspects every failed declaration-level macro expansion in a project's
# DefMap, grouped by phase, normalized reason, and macro-definition origin.
# Works on any repository, including apps that cannot compile locally yet.
#
#   bin/probes/macro_failures ROOT [--entry FILE] [--flag FLAG]...
#                                  [--max-expansions N] [--top N]
#                                  [--samples N] [--json]
#
# Defaults: --max-expansions 0 (uncapped), --top 25, --samples 3.
require "json"
require "../../src/clear_ls"

include ClearLS

::Log.setup(:error, backend: ::Log::IOBackend.new(STDERR))

def usage : NoReturn
  abort "usage: macro_failures ROOT [--entry FILE] [--flag FLAG]... [--max-expansions N] [--top N] [--samples N] [--json]"
end

def flag_name(raw : String) : String
  name = raw.starts_with?("-D") ? raw[2..] : raw
  abort "empty --flag" if name.empty?
  name
end

def origin_of(path : String?, root : String, stdlib_dir : String?) : String
  return "unknown" unless path
  expanded = File.expand_path(path)
  if stdlib_dir && expanded.starts_with?(stdlib_dir)
    return "stdlib"
  end
  rel = if expanded.starts_with?(root + "/")
          expanded[(root.size + 1)..]
        else
          expanded
        end
  if rel.starts_with?("lib/")
    parts = rel.split('/')
    return parts.size >= 2 ? "lib/#{parts[1]}" : "lib"
  end
  expanded.starts_with?(root + "/") ? "workspace" : "external"
end

def normalize_reason(reason : String) : String
  s = reason.strip.gsub(/\s+/, " ")
  s = s.gsub(/can't resolve path .+ in macro/, "can't resolve path <PATH> in macro")
  s = s.gsub(/can't resolve .+/, "can't resolve <EXPR>")
  s = s.gsub(/undefined macro variable or method '[^']+'/, "undefined macro variable or method '<NAME>'")
  s.size > 120 ? "#{s[0, 120]}..." : s
end

def short_path(path : String?, root : String, stdlib_dir : String?) : String
  return "?" unless path
  expanded = File.expand_path(path)
  if stdlib_dir && expanded.starts_with?(stdlib_dir)
    return "stdlib/#{expanded[stdlib_dir.size..].lchop('/')}"
  end
  if expanded.starts_with?(root + "/")
    return expanded[(root.size + 1)..]
  end
  expanded
end

root : String? = nil
entry : String? = nil
flags = [] of String
max_expansions = 0
top_n = 25
samples_n = 3
as_json = false

i = 0
while i < ARGV.size
  arg = ARGV[i]
  case arg
  when "--entry"
    entry = ARGV[i + 1]? || abort "--entry needs a file"
    i += 2
  when "--flag"
    flags << flag_name(ARGV[i + 1]? || abort "--flag needs a name")
    i += 2
  when "--max-expansions"
    max_expansions = (ARGV[i + 1]? || abort "--max-expansions needs an integer").to_i
    i += 2
  when "--top"
    top_n = (ARGV[i + 1]? || abort "--top needs an integer").to_i
    i += 2
  when "--samples"
    samples_n = (ARGV[i + 1]? || abort "--samples needs an integer").to_i
    i += 2
  when "--json"
    as_json = true
    i += 1
  else
    if arg.starts_with?("--")
      abort "unknown option #{arg}"
    elsif root
      usage
    else
      root = arg
      i += 1
    end
  end
end

root_path = File.expand_path(root || usage)
proj = Workspace::Project.detect(root_path)
flags.each { |name| proj.flags << name }
stdlib_dir = proj.stdlib_dir.try { |p| File.expand_path(p) }

vfs = VFS.new
idx = Workspace::Index.new(proj, vfs)
idx.set_expansion_budgets(max_expansions, nil)
failures = [] of Semantics::ExpansionFailure
idx.on_expansion_failure = ->(f : Semantics::ExpansionFailure) { failures << f }

load_time = Time.measure { idx.load }

target_id = if e = entry
              path = File.expand_path(e)
              abort "entry not found: #{path}" unless File.file?(path)
              id = vfs.id_for(VFS.uri_for(path))
              unless idx.entry?(id)
                state = vfs.load(VFS.uri_for(path)) || abort "cannot load #{path}"
                idx.update(state)
              end
              id
            elsif (rp = proj.program_roots.first?)
              vfs.id_for(VFS.uri_for(rp))
            else
              found : FileId? = nil
              idx.each_entry do |id, _|
                next if idx.library_file?(id)
                found = id
                break
              end
              unless found
                idx.each_entry do |id, _|
                  found = id
                  break
                end
              end
              found || abort "no indexed file under #{root_path}"
            end

map : Semantics::DefMap? = nil
build_time = Time.measure { map = idx.def_map_for(target_id) }
map = map.not_nil!
stats = map.stats

by_phase = Hash(String, Int32).new(0)
by_origin = Hash(String, Int32).new(0)
groups = Hash({String, String, String}, Array(Semantics::ExpansionFailure)).new do |h, k|
  h[k] = [] of Semantics::ExpansionFailure
end

failures.each do |f|
  by_phase[f.phase] += 1
  origin = origin_of(f.macro_file || f.call_file, root_path, stdlib_dir)
  by_origin[origin] += 1
  groups[{f.phase, normalize_reason(f.reason), origin}] << f
end

sorted_groups = groups.to_a.sort_by { |(_, list)| -list.size }
attempts = stats.expansions + stats.failed
success_rate = attempts > 0 ? (100.0 * stats.expansions / attempts).round(1) : 100.0

if as_json
  puts({
    root:            root_path,
    indexed_files:   idx.size,
    load_ms:         load_time.total_milliseconds.round(1),
    def_map_ms:      build_time.total_milliseconds.round(1),
    expansions:      stats.expansions,
    expansion_bytes: stats.expansion_bytes,
    failed:          stats.failed,
    success_rate:    success_rate,
    capped:          stats.any_capped?,
    by_phase:        by_phase,
    by_origin:       by_origin,
    groups:          sorted_groups.first(top_n).map do |((phase, reason, origin), list)|
      {
        count:   list.size,
        phase:   phase,
        origin:  origin,
        reason:  reason,
        samples: list.first(samples_n).map do |f|
          {
            macro_name: f.macro_name,
            macro_file: short_path(f.macro_file, root_path, stdlib_dir),
            call_file:  short_path(f.call_file, root_path, stdlib_dir),
            call_line:  f.call_line,
            depth:      f.depth,
            reason:     f.reason,
            snippet:    f.snippet,
          }
        end,
      }
    end,
  }.to_json)
else
  puts "root: #{root_path} (#{idx.size} indexed files, load #{load_time.total_milliseconds.round(1)}ms, def_map #{build_time.total_milliseconds.round(1)}ms)"
  puts "expansions: #{stats.expansions} stored (#{stats.expansion_bytes} bytes), #{stats.failed} failed (#{success_rate}% success, capped=#{stats.any_capped?})"
  if failures.empty?
    puts "no failed expansions"
    exit 0
  end

  puts "\nBy phase:"
  by_phase.to_a.sort_by { |(_, c)| -c }.each do |(phase, c)|
    puts "  #{c.to_s.rjust(5)}  #{phase}"
  end

  puts "\nBy origin:"
  by_origin.to_a.sort_by { |(_, c)| -c }.each do |(origin, c)|
    puts "  #{c.to_s.rjust(5)}  #{origin}"
  end

  puts "\nTop #{Math.min(top_n, sorted_groups.size)} failure groups:"
  sorted_groups.first(top_n).each do |((phase, reason, origin), list)|
    pct = (100.0 * list.size / failures.size).round(1)
    puts "  #{list.size.to_s.rjust(5)} (#{pct.to_s.rjust(5)}%)  [#{phase} | #{origin}]  #{reason}"
    list.first(samples_n).each do |f|
      at = "#{short_path(f.call_file, root_path, stdlib_dir)}:#{f.call_line}"
      extra = f.snippet ? " | #{f.snippet}" : ""
      puts "                  - #{f.macro_name} at #{at} (depth=#{f.depth})#{extra}"
    end
  end
end
