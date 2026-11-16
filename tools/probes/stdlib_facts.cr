# Runs the stdlib export (Phase 20) and prints its size: facts before and
# after the gap filter, by file, and the encoded pack size.
#
#   bin/probes/stdlib_facts [STDLIB_DIR] [--prelude]
require "../../src/clear_ls"
include ClearLS

stdlib = ARGV.find { |a| !a.starts_with?("--") } || Workspace::Project.detect(Dir.current).stdlib_dir || abort "no stdlib"
crystal = ENV["CRYSTAL"]? || "crystal"

all = nil.as(Array(Compiler::Exporter::MethodFact)?)
elapsed = Time.measure do
  dir = File.tempname("stdlib-facts-probe")
  Dir.mkdir_p(dir)
  File.write(File.join(dir, "program.cr"), Compiler::Exporter.stdlib_program(stdlib, ARGV.includes?("--prelude")))
  r = Compiler::Job.new(crystal, ["build", "--no-codegen", "--no-color", "program.cr"], chdir: dir, env: {"CRYSTAL_PATH" => stdlib}, timeout: 600.seconds).wait
  abort "compile failed: #{r.stderr.lines.last?}" unless r.success?
  all = Compiler::Exporter::Facts.parse(r.stdout).methods
  FileUtils.rm_rf(dir)
end
methods = all.not_nil!
puts "compile: #{elapsed.total_seconds.round(2)} s, #{methods.size} method facts"

gaps = [] of Compiler::Exporter::MethodFact
t = Time.measure { gaps = Workspace::CompilerFacts.gaps(methods, ->(p : String) { File.read(p) if File.file?(p) }) }
puts "gaps: #{gaps.size} (filter #{t.total_milliseconds.round} ms)"
gaps.group_by { |m| m.file.lchop(stdlib).lchop('/') }.to_a.sort_by! { |(_, v)| -v.size }.first(15).each do |f, v|
  puts "  #{v.size.to_s.rjust(5)} #{f}"
end

export = Compiler::StdlibExport.new(crystal, stdlib)
facts = nil.as(Workspace::CompilerFacts?)
t = Time.measure { facts = export.run }
facts = facts || abort "export failed"
w = Cache::Writer.new(Cache::PackKind::Facts, "probe")
w.add(Cache::FileMeta.new("stdlib", 0_i64, 0_i64, 0_u64)) { |p| Cache.write_facts(p, facts) }
path = File.tempname("stdlib-facts", ".pack")
w.write(path)
puts "export: #{t.total_seconds.round(2)} s, #{facts.methods.size} methods, #{facts.ivars.size} ivars, pack #{File.size(path) // 1024} KiB"
File.delete(path)
