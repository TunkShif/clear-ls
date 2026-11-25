# Compiler side of tools/macro_diff (issue #25, stage 4). Linked with the
# compiler itself; build with `tools/macro_diff/build.sh`.
#
#   compiler_sites sites ENTRY.cr... < sites.jsonl
#     Type-checks the program of the ENTRY files once (like
#     `crystal build --no-codegen`), then prints one JSON line per input
#     site {"id", "path", "line", "col"} (1-based; col = column of the
#     method name, of `[` for `Di[...]`):
#       {"id", "found", "expansions": [...], "types": [...]}
#     `expansions` is the first-level expansion of the macro call (the
#     macro's output text, parsed and printed by the compiler's parser); `types` is the call's type. Both have one
#     entry per distinct value over all typed instantiations of the
#     enclosing def. `found` is false when no typed code holds an expanded
#     macro call at the site; then `plain` is true when typed code has a
#     call there that is not a macro call, false when the compiler never
#     typed the code (def not instantiated, `flag?` branch not taken).
#
#   compiler_sites normalize < texts.jsonl
#     {"id", "text"} -> {"id", "text"} with the text parsed and printed by
#     the compiler's parser (`"text": null, "error": ...` when it does not
#     parse). Used on clear-ls expansions so both sides print the same way.
#
# Output texts have `__temp_N` renumbered from 1 in order of appearance.
#
# CRYSTAL_PATH must be set (`crystal env CRYSTAL_PATH`). Flags: `-Dname`
# arguments before the entries are added to the program's flags.
require "compiler/requires"
require "json"

# The cleanup transformer replaces each expanded macro call with its
# expansion, so the call sites are lost. It still runs with `no_cleanup`
# on some paths (`macro finished` hook code, constant values), and it
# goes into the bodies of the defs it reaches. Turn it off entirely: it
# runs after typing, so the types are the same.
class Crystal::ASTNode
  def transform(transformer : Crystal::CleanupTransformer)
    self
  end
end

def renumber(text : String) : String
  seen = {} of String => String
  text.gsub(/__temp_\d+/) { |m| seen[m] ||= "__temp_#{seen.size + 1}" }
end

def print_node(node : Crystal::ASTNode) : String
  renumber(String.build { |io| node.to_s(io, emit_doc: true) }.strip)
end

# The macro's output text, parsed and printed again. The expanded node
# itself has been through the normalizer (`unless` is an `if`, `Nop`s
# print as empty lines); its parser's virtual file keeps the text.
def expansion_text(expanded : Crystal::ASTNode) : String
  node = expanded.is_a?(Crystal::Expressions) && expanded.location.nil? ? expanded.expressions.first? : expanded
  if (vf = node.try(&.location).try(&.filename)).is_a?(Crystal::VirtualFile)
    normalize(vf.source) || print_node(expanded)
  else
    print_node(expanded)
  end
end

def normalize(text : String) : String?
  print_node(Crystal::Parser.new(text).parse)
rescue Crystal::SyntaxException
  nil
end

# Records every expanded macro call with a source location, also inside
# expansions: a block body pasted by `{{ yield }}` keeps the locations of
# the source, and only that copy is typed.
class SiteCollector < Crystal::Visitor
  alias Key = {String, Int32, Int32}
  getter expansions = Hash(Key, Set(String)).new { |h, k| h[k] = Set(String).new }
  getter types = Hash(Key, Set(String)).new { |h, k| h[k] = Set(String).new }
  getter plain = Set(Key).new

  def initialize(@files : Set(String))
  end

  # The compiler names stdlib files after CRYSTAL_PATH as written
  # (`.../bin/../share/crystal/src/...`); sites have normalized paths.
  @real = {} of String => String

  private def site_file(loc : Crystal::Location) : String?
    file = loc.original_filename || return nil
    file = @real[file] ||= File.expand_path(file)
    @files.includes?(file) ? file : nil
  end

  def visit(node : Crystal::Call)
    if (loc = (node.name_location || node.location)) && (file = site_file(loc))
      key = {file, loc.line_number, loc.column_number}
      if expanded = node.expanded
        @expansions[key] << expansion_text(expanded)
        @types[key] << (node.type?.try(&.to_s) || "<untyped>")
      else
        @plain << key
      end
    end
    node.expanded.try &.accept(self)
    true
  end

  # Required files and top-level macro code are kept in `expanded`.
  def visit(node : Crystal::Require | Crystal::MacroIf | Crystal::MacroFor | Crystal::MacroExpression)
    node.expanded.try &.accept(self)
    false
  end

  def visit(node : Crystal::Def)
    # Untyped def bodies hold no expansions; typed ones are visited from
    # their instance containers.
    false
  end

  def visit(node : Crystal::ASTNode)
    true
  end

  def visit_typed(d : Crystal::Def)
    d.body.accept(self)
  end
end

def each_typed_def(type : Crystal::Type, seen : Set(UInt64), &block : Crystal::Def ->) : Nil
  return if seen.includes?(type.object_id)
  seen << type.object_id
  if type.is_a?(Crystal::NamedType) || type.is_a?(Crystal::Program) || type.is_a?(Crystal::FileModule)
    type.types?.try &.each_value { |t| each_typed_def(t, seen, &block) }
  end
  if type.is_a?(Crystal::GenericType)
    type.each_instantiated_type { |t| each_typed_def(t, seen, &block) }
  end
  each_typed_def(type.metaclass, seen, &block) if type.metaclass != type
  if type.is_a?(Crystal::DefInstanceContainer)
    type.def_instances.each_value { |d| block.call(d) }
  end
end

case ARGV.shift?
when "sites"
  flags = ARGV.select(&.starts_with?("-D")).map(&.lchop("-D"))
  entries = ARGV.reject(&.starts_with?("-D")).map { |e| File.expand_path(e) }
  abort "usage: compiler_sites sites [-Dflag...] ENTRY.cr... < sites.jsonl" if entries.empty?
  sites = STDIN.each_line.map { |l| JSON.parse(l) }.to_a

  compiler = Crystal::Compiler.new
  compiler.no_codegen = true
  compiler.no_cleanup = true
  compiler.flags.concat(flags)
  sources = entries.map { |e| Crystal::Compiler::Source.new(e, File.read(e)) }
  result = begin
    compiler.compile(sources, "macro_diff_unused")
  rescue ex : Crystal::CodeError
    # Last line: the error message (run.py reports it).
    STDERR.puts ex.to_s
    STDERR.puts "compile error: #{ex.message.try(&.lines.find(&.starts_with?("Error: "))) || ex.class}"
    exit 1
  end

  files = sites.map { |s| File.expand_path(s["path"].as_s) }.to_set
  collector = SiteCollector.new(files)
  result.node.accept(collector)
  seen = Set(UInt64).new
  each_typed_def(result.program, seen) { |d| collector.visit_typed(d) }
  result.program.file_modules.each_value do |fm|
    each_typed_def(fm, seen) { |d| collector.visit_typed(d) }
  end

  sites.each do |s|
    key = {File.expand_path(s["path"].as_s), s["line"].as_i, s["col"].as_i}
    exps = collector.expansions[key]?
    puts({id: s["id"], found: !exps.nil?, plain: exps.nil? && collector.plain.includes?(key), expansions: exps.try(&.to_a) || [] of String,
          types: collector.types[key]?.try(&.to_a) || [] of String}.to_json)
  end
when "normalize"
  STDIN.each_line do |l|
    j = JSON.parse(l)
    begin
      puts({id: j["id"], text: print_node(Crystal::Parser.new(j["text"].as_s).parse)}.to_json)
    rescue ex : Crystal::SyntaxException
      puts({id: j["id"], text: nil, error: ex.message}.to_json)
    end
  end
else
  abort "usage: compiler_sites (sites [-Dflag...] ENTRY.cr... | normalize) < input.jsonl"
end
