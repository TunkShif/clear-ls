# Benchmarks the statically linked `tree-sitter-crystal` grammar: parser
# metadata/footprint, cold vs warm batch parse throughput (raw C runtime and
# `Syntax::Parser`), per-file throughput percentiles & slowest outliers, and
# incremental 1-char edit reparse latency.
#
#   bin/probes/grammar_bench [OPTIONS] [DIR|FILE...]
#
# Targets (default: --stdlib):
#   --stdlib        Crystal standard library (from `crystal env CRYSTAL_PATH`)
#   --ext           lib/ and tools/external/{marten,athena}/src
#   --repo          this repository's src/ and spec/
#
# Options:
#   --runs N        parse iterations (default: 4; run 1 is cold, 2..N warm)
#   --top N         slowest warm files to show (default: 10)
#   --edits N       incremental 1-char edit iterations per large file (default: 50; 0 skips)
#   --json          emit machine-readable JSON instead of text tables
require "json"
require "option_parser"
require "../../src/clear_ls"

lib LibTreeSitter
  fun ts_language_state_count(TSLanguage*) : LibC::UInt32T
end

::Log.setup(:error)

private record SourceFile, path : String, text : String

private record IterResult,
  ms : Float64,
  mb_per_s : Float64,
  errors : Int32

private record FileTiming,
  path : String,
  bytes : Int32,
  ms : Float64,
  bytes_per_ms : Float64

private record IncResult,
  path : String,
  bytes : Int32,
  fresh_us : Float64,
  raw_inc_us : Float64,
  reparse_us : Float64

private def collect_cr_files(roots : Array(String)) : Array(String)
  files = [] of String
  roots.each do |root|
    next unless File.exists?(root)
    if File.file?(root)
      files << root if root.ends_with?(".cr")
      next
    end
    Dir.glob(File.join(root, "**", "*.cr")).each do |p|
      files << p if File.file?(p)
    end
  end
  files.uniq!
  files.sort!
  files
end

private def detect_stdlib_dir : String
  project = ClearLS::Workspace::Project.detect(Dir.current)
  if dir = project.stdlib_dir
    return dir if Dir.exists?(dir)
  end
  out = `crystal env CRYSTAL_PATH 2>/dev/null`.strip
  out.split(':').reverse_each do |entry|
    next if entry.empty? || entry == "lib"
    return entry if Dir.exists?(entry)
  end
  abort "could not locate Crystal stdlib directory"
end

private def median(values : Array(Float64)) : Float64
  return 0.0 if values.empty?
  s = values.sort
  mid = s.size // 2
  s.size.odd? ? s[mid] : (s[mid - 1] + s[mid]) / 2.0
end

private def percentile(sorted : Array(Float64), pct : Int32) : Float64
  return 0.0 if sorted.empty?
  idx = ((sorted.size - 1) * pct) // 100
  sorted[idx.clamp(0, sorted.size - 1)]
end

private def parse_header_define(text : String, name : String) : Int64?
  if m = text.match(/^\s*#define\s+#{Regex.escape(name)}\s+(\d+)/m)
    m[1].to_i64?
  end
end

private def read_grammar_meta : NamedTuple(
  abi: UInt32,
  states: UInt32,
  symbols: UInt32,
  fields: UInt32,
  large_states: Int64?,
  external_tokens: Int64?,
  parser_c_bytes: Int64?,
  parser_o_bytes: Int64?,
  scanner_o_bytes: Int64?)
  lang = ClearLS::Syntax::Grammar.language
  abi = ClearLS::Syntax::Grammar.abi_version
  states = LibTreeSitter.ts_language_state_count(lang)
  symbols = LibTreeSitter.ts_language_symbol_count(lang)
  fields = LibTreeSitter.ts_language_field_count(lang)

  parser_c = "vendor/tree-sitter-crystal/src/parser.c"
  large_states : Int64? = nil
  external_tokens : Int64? = nil
  parser_c_bytes : Int64? = nil
  if File.file?(parser_c)
    parser_c_bytes = File.size(parser_c)
    head = File.open(parser_c, "r") { |f| f.gets_to_end.byte_slice(0, Math.min(2048, parser_c_bytes.to_i)) }
    large_states = parse_header_define(head, "LARGE_STATE_COUNT")
    external_tokens = parse_header_define(head, "EXTERNAL_TOKEN_COUNT")
  end

  parser_o = "build/obj/crystal-parser.o"
  scanner_o = "build/obj/crystal-scanner.o"
  {
    abi:             abi,
    states:          states,
    symbols:         symbols,
    fields:          fields,
    large_states:    large_states,
    external_tokens: external_tokens,
    parser_c_bytes:  parser_c_bytes,
    parser_o_bytes:  File.file?(parser_o) ? File.size(parser_o) : nil,
    scanner_o_bytes: File.file?(scanner_o) ? File.size(scanner_o) : nil,
  }
end

private def bench_raw_batch(files : Array(SourceFile), runs : Int32) : {Array(IterResult), Array(FileTiming)}
  lang = ClearLS::Syntax::Grammar.language
  parser = LibTreeSitter.ts_parser_new
  abort "failed to set language" unless LibTreeSitter.ts_parser_set_language(parser, lang)

  total_bytes = files.sum(&.text.bytesize.to_i64)
  iters = [] of IterResult
  best_file_ms = Array(Float64).new(files.size, Float64::INFINITY)

  begin
    runs.times do |iter|
      record_files = (iter > 0 || runs == 1)
      errors = 0
      t0 = Time.instant
      files.each_with_index do |sf, idx|
        f0 = record_files ? Time.instant : t0
        raw = LibTreeSitter.ts_parser_parse_string(
          parser,
          Pointer(LibTreeSitter::TSTree).null,
          sf.text,
          sf.text.bytesize.to_u32,
        )
        if record_files
          fms = (Time.instant - f0).total_milliseconds
          best_file_ms[idx] = fms if fms < best_file_ms[idx]
        end
        if !raw.null?
          errors += 1 if LibTreeSitter.ts_node_has_error(LibTreeSitter.ts_tree_root_node(raw))
          LibTreeSitter.ts_tree_delete(raw)
        else
          errors += 1
        end
      end
      ms = (Time.instant - t0).total_milliseconds
      mb_s = ms > 0.0 ? (total_bytes.to_f64 / 1_000_000.0) / (ms / 1000.0) : 0.0
      iters << IterResult.new(ms, mb_s, errors)
    end
  ensure
    LibTreeSitter.ts_parser_delete(parser)
  end

  last_timings = Array(FileTiming).new(files.size) do |idx|
    sf = files[idx]
    fms = best_file_ms[idx]
    bpm = fms > 0.0 ? sf.text.bytesize.to_f64 / fms : 0.0
    FileTiming.new(sf.path, sf.text.bytesize, fms, bpm)
  end

  {iters, last_timings}
end

private def bench_wrapper_batch(files : Array(SourceFile), runs : Int32) : Array(IterResult)
  total_bytes = files.sum(&.text.bytesize.to_i64)
  parser = ClearLS::Syntax::Parser.new
  iters = [] of IterResult
  begin
    runs.times do
      errors = 0
      t0 = Time.instant
      files.each do |sf|
        tree = parser.parse(sf.text)
        errors += 1 if tree.has_error?
        tree.dispose
      end
      ms = (Time.instant - t0).total_milliseconds
      mb_s = ms > 0.0 ? (total_bytes.to_f64 / 1_000_000.0) / (ms / 1000.0) : 0.0
      iters << IterResult.new(ms, mb_s, errors)
    end
  ensure
    parser.dispose
  end
  iters
end

private def bench_incremental(files : Array(SourceFile), edits : Int32) : Array(IncResult)
  return [] of IncResult if edits <= 0 || files.empty?

  # Pick up to 5 largest files (>= 8 KB) to cover realistic big-file editing.
  candidates = files.select { |f| f.text.bytesize >= 8192 }.sort_by { |f| -f.text.bytesize }.first(5)
  candidates = files.sort_by { |f| -f.text.bytesize }.first(3) if candidates.empty?

  lang = ClearLS::Syntax::Grammar.language
  raw_parser = LibTreeSitter.ts_parser_new
  abort "failed to set language" unless LibTreeSitter.ts_parser_set_language(raw_parser, lang)
  syn_parser = ClearLS::Syntax::Parser.new
  results = [] of IncResult

  begin
    candidates.each do |sf|
      text = sf.text
      mid = (text.bytesize // 2).to_u32
      # Clamp to an ASCII char boundary if needed.
      while mid > 0 && (text.byte_at(mid) & 0xC0) == 0x80
        mid -= 1
      end

      row = 0_u32
      col = 0_u32
      i = 0_u32
      while i < mid
        if text.byte_at(i) == '\n'.ord
          row += 1
          col = 0_u32
        else
          col += 1
        end
        i += 1
      end

      edit = ClearLS::Syntax::TextEdit.insert(mid, "x")
      text2 = edit.apply(text)

      # Fresh baseline (warm)
      warm_t = LibTreeSitter.ts_parser_parse_string(raw_parser, Pointer(LibTreeSitter::TSTree).null, text, text.bytesize.to_u32)
      LibTreeSitter.ts_tree_delete(warm_t)

      f0 = Time.instant
      base_raw = LibTreeSitter.ts_parser_parse_string(raw_parser, Pointer(LibTreeSitter::TSTree).null, text, text.bytesize.to_u32)
      fresh_us = (Time.instant - f0).total_microseconds

      # Raw ts_tree_edit + ts_parser_parse_string
      ts_edit = LibTreeSitter::TSInputEdit.new(
        start_byte: mid,
        old_end_byte: mid,
        new_end_byte: mid + 1,
        start_point: LibTreeSitter::TSPoint.new(row: row, column: col),
        old_end_point: LibTreeSitter::TSPoint.new(row: row, column: col),
        new_end_point: LibTreeSitter::TSPoint.new(row: row, column: col + 1),
      )

      raw_total_us = 0.0
      edits.times do
        copy = LibTreeSitter.ts_tree_copy(base_raw)
        e0 = Time.instant
        LibTreeSitter.ts_tree_edit(copy, pointerof(ts_edit))
        nt = LibTreeSitter.ts_parser_parse_string(raw_parser, copy, text2, text2.bytesize.to_u32)
        raw_total_us += (Time.instant - e0).total_microseconds
        LibTreeSitter.ts_tree_delete(copy)
        LibTreeSitter.ts_tree_delete(nt) unless nt.null?
      end
      LibTreeSitter.ts_tree_delete(base_raw)

      # Full Syntax::Parser#reparse (includes String edit + LineIndex + changed_ranges)
      base_tree = syn_parser.parse(text)
      rep_total_us = 0.0
      edits.times do
        e0 = Time.instant
        nt = syn_parser.reparse(base_tree, {edit})
        rep_total_us += (Time.instant - e0).total_microseconds
        nt.dispose
      end
      base_tree.dispose

      results << IncResult.new(
        sf.path,
        text.bytesize,
        fresh_us,
        raw_total_us / edits,
        rep_total_us / edits,
      )
    end
  ensure
    LibTreeSitter.ts_parser_delete(raw_parser)
    syn_parser.dispose
  end

  results
end

private def short_path(path : String) : String
  if idx = path.rindex("/src/")
    path[(idx + 5)..]
  elsif path.starts_with?(Dir.current + "/")
    path[(Dir.current.size + 1)..]
  else
    path
  end
end

target = "stdlib"
runs = 4
top_n = 10
edits = 50
emit_json = false
explicit_paths = [] of String

OptionParser.parse do |p|
  p.banner = "Usage: grammar_bench [OPTIONS] [DIR|FILE...]"
  p.on("--stdlib", "Benchmark the Crystal stdlib (default)") { target = "stdlib" }
  p.on("--ext", "Benchmark lib/ and tools/external/{marten,athena}/src") { target = "ext" }
  p.on("--repo", "Benchmark this repository's src/ and spec/") { target = "repo" }
  p.on("--runs N", "Parse iterations (default 4)") { |v| runs = Math.max(1, v.to_i) }
  p.on("--top N", "Slowest warm files to show (default 10)") { |v| top_n = Math.max(0, v.to_i) }
  p.on("--edits N", "Incremental 1-char edit iterations (default 50)") { |v| edits = Math.max(0, v.to_i) }
  p.on("--json", "Emit JSON summary") { emit_json = true }
  p.on("-h", "--help", "Show help") { puts p; exit 0 }
  p.unknown_args { |args| explicit_paths.concat(args) }
end

roots =
  if !explicit_paths.empty?
    target = "custom"
    explicit_paths.map { |a| File.expand_path(a) }
  else
    case target
    when "stdlib" then [detect_stdlib_dir]
    when "ext"
      ["lib", "tools/external/marten/src", "tools/external/athena/src"].select { |d| Dir.exists?(d) }
    when "repo" then ["src", "spec"].select { |d| Dir.exists?(d) }
    else             [detect_stdlib_dir]
    end
  end

paths = collect_cr_files(roots)
abort "no .cr files found under #{roots.inspect}" if paths.empty?

files = paths.map { |p| SourceFile.new(p, File.read(p)) }
total_bytes = files.sum(&.text.bytesize.to_i64)
meta = read_grammar_meta

raw_iters, file_timings = bench_raw_batch(files, runs)
wrap_iters = bench_wrapper_batch(files, Math.min(runs, 2))
inc_results = bench_incremental(files, edits)

warm_raw = raw_iters.size > 1 ? raw_iters[1..] : raw_iters
warm_raw_ms = median(warm_raw.map(&.ms))
warm_raw_best_ms = warm_raw.min_of(&.ms)
warm_raw_mb_s = warm_raw_ms > 0.0 ? (total_bytes.to_f64 / 1_000_000.0) / (warm_raw_ms / 1000.0) : 0.0
warm_raw_best_mb_s = warm_raw_best_ms > 0.0 ? (total_bytes.to_f64 / 1_000_000.0) / (warm_raw_best_ms / 1000.0) : 0.0
warm_wrap = wrap_iters.last

bpms = file_timings.select { |t| t.bytes_per_ms > 0.0 }.map(&.bytes_per_ms).sort
slow_by_bpm = file_timings.select { |t| t.bytes >= 2048 && t.ms > 0.0 }.sort_by(&.bytes_per_ms).first(top_n)
slow_by_ms = file_timings.sort_by { |t| -t.ms }.first(top_n)

if emit_json
  JSON.build(STDOUT, indent: 2) do |j|
    j.object do
      j.field "target", target
      j.field "files", files.size
      j.field "total_bytes", total_bytes
      j.field "errors", raw_iters.last.errors
      j.field "grammar" do
        j.object do
          j.field "abi", meta[:abi]
          j.field "state_count", meta[:states]
          j.field "large_state_count", meta[:large_states]
          j.field "symbol_count", meta[:symbols]
          j.field "field_count", meta[:fields]
          j.field "external_token_count", meta[:external_tokens]
          j.field "parser_c_bytes", meta[:parser_c_bytes]
          j.field "parser_o_bytes", meta[:parser_o_bytes]
          j.field "scanner_o_bytes", meta[:scanner_o_bytes]
        end
      end
      j.field "raw_cold_ms", raw_iters.first.ms.round(2)
      j.field "raw_cold_mb_s", raw_iters.first.mb_per_s.round(2)
      j.field "raw_warm_median_ms", warm_raw_ms.round(2)
      j.field "raw_warm_median_mb_s", warm_raw_mb_s.round(2)
      j.field "raw_warm_best_ms", warm_raw_best_ms.round(2)
      j.field "raw_warm_best_mb_s", warm_raw_best_mb_s.round(2)
      j.field "wrapper_warm_ms", warm_wrap.ms.round(2)
      j.field "wrapper_warm_mb_s", warm_wrap.mb_per_s.round(2)
      j.field "percentiles_bytes_per_ms" do
        j.object do
          {5, 25, 50, 75, 95}.each { |p| j.field "p#{p}", percentile(bpms, p).round(0).to_i64 }
        end
      end
      j.field "incremental" do
        j.array do
          inc_results.each do |r|
            j.object do
              j.field "file", short_path(r.path)
              j.field "bytes", r.bytes
              j.field "fresh_us", r.fresh_us.round(1)
              j.field "raw_inc_us", r.raw_inc_us.round(1)
              j.field "reparse_us", r.reparse_us.round(1)
            end
          end
        end
      end
    end
  end
  puts
  exit 0
end

puts "=== Grammar metadata ==="
printf "  abi=%d states=%d", meta[:abi], meta[:states]
if ls = meta[:large_states]
  printf " large_states=%d", ls
end
printf " symbols=%d fields=%d", meta[:symbols], meta[:fields]
if et = meta[:external_tokens]
  printf " external_tokens=%d", et
end
puts
pc = meta[:parser_c_bytes]
po = meta[:parser_o_bytes]
so = meta[:scanner_o_bytes]
if pc || po || so
  parts = [] of String
  parts << "parser.c=#{(pc.to_f64 / 1_000_000.0).round(2)} MB" if pc
  parts << "crystal-parser.o=#{(po.to_f64 / 1_000_000.0).round(2)} MB" if po
  parts << "crystal-scanner.o=#{(so.to_f64 / 1_000.0).round(1)} KB" if so
  puts "  sizes: #{parts.join("  ")}"
end

puts "\n=== Batch parse (#{target}: #{files.size} files, #{(total_bytes.to_f64 / 1_000_000.0).round(2)} MB, errors=#{raw_iters.last.errors}) ==="
raw_iters.each_with_index do |it, idx|
  label = idx == 0 ? "cold" : "warm"
  printf "  raw iter %d (%s): %7.2f ms  (%5.2f MB/s)\n", idx + 1, label, it.ms, it.mb_per_s
end
printf "  raw warm median: %7.2f ms  (%5.2f MB/s)   best: %7.2f ms (%5.2f MB/s)\n",
  warm_raw_ms, warm_raw_mb_s, warm_raw_best_ms, warm_raw_best_mb_s
printf "  Syntax::Parser:  %7.2f ms  (%5.2f MB/s)   overhead: %+.1f%%\n",
  warm_wrap.ms, warm_wrap.mb_per_s, warm_raw_ms > 0.0 ? ((warm_wrap.ms - warm_raw_ms) / warm_raw_ms * 100.0) : 0.0
printf "  file bytes/ms:   p5=%.0f  p25=%.0f  p50=%.0f  p75=%.0f  p95=%.0f\n",
  percentile(bpms, 5), percentile(bpms, 25), percentile(bpms, 50), percentile(bpms, 75), percentile(bpms, 95)

if top_n > 0 && !slow_by_bpm.empty?
  puts "\n=== Slowest #{slow_by_bpm.size} warm files by throughput (>= 2 KB) ==="
  slow_by_bpm.each do |t|
    printf "  %7.0f B/ms  %6.2f ms  %7d B  %s\n", t.bytes_per_ms, t.ms, t.bytes, short_path(t.path)
  end
end

if top_n > 0 && !slow_by_ms.empty?
  puts "\n=== Top #{slow_by_ms.size} warm files by parse time ==="
  slow_by_ms.each do |t|
    printf "  %6.2f ms  %7.0f B/ms  %7d B  %s\n", t.ms, t.bytes_per_ms, t.bytes, short_path(t.path)
  end
end

unless inc_results.empty?
  puts "\n=== Incremental 1-char insert (#{edits} iters each) ==="
  inc_results.each do |r|
    raw_x = r.raw_inc_us > 0.0 ? r.fresh_us / r.raw_inc_us : 0.0
    rep_x = r.reparse_us > 0.0 ? r.fresh_us / r.reparse_us : 0.0
    printf "  %-42s %7d B  fresh=%8.1f us  raw_inc=%6.1f us (%5.1fx)  reparse=%6.1f us (%5.1fx)\n",
      short_path(r.path), r.bytes, r.fresh_us, r.raw_inc_us, raw_x, r.reparse_us, rep_x
  end
end
