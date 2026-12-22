# Measures passive CompilerFacts delta telemetry on a Crystal project: runs
# the compiler facts exporter (`crystal build --no-codegen`), applies the
# exported facts to clear-ls's DefMap with a detailed `FactsDelta` collector,
# and groups `missing_owner`, `missing_member` (inside macro/inline/hook spans
# vs other), and `attached_body` deltas for macro-parity gap discovery.
#
#   bin/probes/facts_delta ROOT [--entry FILE] [--flag FLAG]...
#                               [--stdlib] [--top N] [--samples N] [--json]
#
# Defaults: --top 30, --samples 3.
require "file_utils"
require "json"
require "../../src/clear_ls"

include ClearLS

::Log.setup(:error, backend: ::Log::IOBackend.new(STDERR))

def usage : NoReturn
  abort "usage: facts_delta ROOT [--entry FILE] [--flag FLAG]... [--stdlib] [--top N] [--samples N] [--json]"
end

def flag_name(raw : String) : String
  name = raw.starts_with?("-D") ? raw[2..] : raw
  abort "empty --flag" if name.empty?
  name
end

def short_path(path : String, root : String, stdlib_dir : String?) : String
  expanded = File.expand_path(path)
  if stdlib_dir && expanded.starts_with?(stdlib_dir)
    return "stdlib/#{expanded[stdlib_dir.size..].lchop('/')}"
  end
  if expanded.starts_with?(root + "/")
    return expanded[(root.size + 1)..]
  end
  expanded
end

def kind_str(kind : Workspace::FactsDelta::Kind) : String
  case kind
  when .missing_owner?  then "missing_owner"
  when .missing_member? then "missing_member"
  when .attached_body?  then "attached_body"
  else                       "other"
  end
end

root : String? = nil
entry : String? = nil
flags = [] of String
include_stdlib = false
top_n = 30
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
  when "--stdlib"
    include_stdlib = true
    i += 1
  when "--top"
    top_n = (ARGV[i + 1]? || abort "--top needs an integer").to_i
    i += 2
  when "--samples"
    samples_n = (ARGV[i + 1]? || abort "--samples needs an integer").to_i
    i += 2
  when "--json"
    as_json = true
    i += 1
  when "-h", "--help"
    usage
  else
    if arg.starts_with?("--")
      abort "unknown option #{arg}"
    elsif root
      usage
    else
      root = File.expand_path(arg)
      i += 1
    end
  end
end

root_dir = root || usage
proj = Workspace::Project.detect(root_dir)
flags.each { |f| proj.flags << f }
crystal = ENV["CRYSTAL"]? || "crystal"

vfs = VFS.new
idx = Workspace::Index.new(proj, vfs)
load_span = Time.measure { idx.load }

entry_path = if e = entry
               File.expand_path(e)
             elsif first = proj.program_roots.first?
               first
             else
               abort "no entry point found for #{root_dir}; pass --entry FILE"
             end
abort "entry not found: #{entry_path}" unless File.file?(entry_path)

target_id = vfs.id_for(VFS.uri_for(entry_path))
unless idx.entry?(target_id)
  state = vfs.load(VFS.uri_for(entry_path)) || abort "cannot load #{entry_path}"
  idx.update(state)
end

roots = [root_dir, File.realpath(root_dir)].uniq
exporter_path = File.tempname("facts-delta-exporter", ".cr")
File.write(exporter_path, Compiler::Exporter.source(roots))

compile_result = nil.as(Compiler::Job::Result?)
compile_span = Time.measure do
  tc = Compiler::Toolchain.new(crystal, root_dir)
  compile_result = tc.check(entry_path, extra: [exporter_path], flags: flags).wait
end
File.delete(exporter_path) if File.exists?(exporter_path)

res = compile_result.not_nil!
unless res.success?
  abort "compiler check failed (exit=#{res.exit_code}):\n#{res.stderr}"
end

parsed = Compiler::Exporter::Facts.parse(res.stdout)
project_facts = Workspace::CompilerFacts.snapshot(
  parsed.methods || [] of Compiler::Exporter::MethodFact,
  parsed.ivars || [] of Compiler::Exporter::IvarFact,
)
idx.facts = project_facts

if include_stdlib && (std = proj.stdlib_dir)
  std_facts = Compiler::StdlibExport.new(crystal, std).run || abort "stdlib facts export failed"
  idx.stdlib_facts = std_facts
end

delta = Workspace::FactsDelta.new(detailed: true)
idx.facts_delta = delta
map = nil.as(Semantics::DefMap?)
def_map_span = Time.measure { map = idx.def_map_for(target_id) }
map = map.not_nil!

grouped = Hash({String, String, String}, Array(Workspace::FactsDelta::Entry)).new do |h, k|
  h[k] = [] of Workspace::FactsDelta::Entry
end
delta.entries.each do |e|
  grouped[{kind_str(e.kind), e.span_kind, e.span_label}] << e
end
sorted_groups = grouped.to_a.sort_by! { |(k, list)| {-list.size, k[0], k[1], k[2]} }

if as_json
  puts({
    root:   root_dir,
    entry:  entry_path,
    timing: {
      load_ms:    load_span.total_milliseconds.round(1),
      compile_ms: compile_span.total_milliseconds.round(1),
      def_map_ms: def_map_span.total_milliseconds.round(1),
    },
    facts: {
      exported_methods: project_facts.methods.size,
      exported_ivars:   project_facts.ivars.size,
      applied_members:  idx.fact_members,
      attached_facts:   map.attached_facts.size,
    },
    delta: {
      missing_owner:        delta.missing_owner_count,
      missing_member:       delta.missing_member_count,
      missing_member_macro: delta.missing_member_macro_count,
      missing_member_other: delta.missing_member_count - delta.missing_member_macro_count,
      attached_body:        delta.attached_body_count,
    },
    groups: sorted_groups.first(top_n).map do |(k, list)|
      {
        kind:       k[0],
        span_kind:  k[1],
        span_label: k[2],
        count:      list.size,
        samples:    list.first(samples_n).map do |e|
          {
            owner:       e.owner,
            class_level: e.class_level,
            name:        e.name,
            file:        short_path(e.file, root_dir, proj.stdlib_dir),
            line:        e.line,
          }
        end,
      }
    end,
  }.to_json)
else
  puts "facts_delta: #{root_dir} (entry: #{short_path(entry_path, root_dir, proj.stdlib_dir)})"
  puts "  timing: load=#{load_span.total_milliseconds.round(1)}ms compile=#{compile_span.total_milliseconds.round(1)}ms def_map=#{def_map_span.total_milliseconds.round(1)}ms"
  puts "  facts:  exported=#{project_facts.methods.size} methods, #{project_facts.ivars.size} ivars; applied=#{idx.fact_members}; attached_bodies=#{map.attached_facts.size}"
  puts "  delta:  #{delta.summary}"

  unless sorted_groups.empty?
    puts "\nTop #{Math.min(top_n, sorted_groups.size)} groups (of #{sorted_groups.size}):"
    sorted_groups.first(top_n).each do |(k, list)|
      label = k[2].empty? ? "-" : k[2]
      puts "  #{list.size.to_s.rjust(5)}  [#{k[0]}] #{k[1]} (#{label})"
      list.first(samples_n).each do |e|
        sep = e.owner.empty? ? "" : (e.class_level ? "." : "#")
        puts "           #{e.owner}#{sep}#{e.name}  @ #{short_path(e.file, root_dir, proj.stdlib_dir)}:#{e.line}"
      end
    end
  end
end
