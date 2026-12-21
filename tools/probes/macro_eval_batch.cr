# Evaluates every top-level inline macro (`{% ... %}`) and call to a
# top-level `macro` definition in FILE.cr through `Macros::Expander` with
# `stdout_io` capture. Each top-level case runs independently so a single
# `Macros::Failed` does not abort the batch.
#
#   bin/probes/macro_eval_batch FILE.cr
#
# When a top-level statement is immediately preceded by `# CASE:<id>` and
# fails evaluation, prints `@CASE\t<id>\tFAIL\t<reason>`.
require "../../src/clear_ls"

include ClearLS

::Log.setup(:error, backend: ::Log::IOBackend.new(STDERR))

path = ARGV[0]? || abort "usage: macro_eval_batch FILE.cr"
full_path = File.expand_path(path)
text = File.read(full_path)
tree = Syntax::Parser.new.parse(text)
fid = FileId.new(1_u32)

# Map 0-based line -> `# CASE:<id>` tag from comments in the file.
case_tags = {} of Int32 => String
text.each_line.with_index do |line, idx|
  if m = line.match(/\A\s*#\s*CASE:(\S+)/)
    case_tags[idx] = m[1]
  end
end

macros = {} of String => Syntax::Node
expander_host = Macros::Host.new

def emit_failure(case_id : String?, line : Int32, msg : String) : Nil
  clean = msg.gsub(/[\r\n\t]+/, " ").strip
  if id = case_id
    puts "@CASE\t#{id}\tFAIL\t#{clean}"
  else
    puts "@LINE\t#{line}\tFAIL\t#{clean}"
  end
end

tree.root.named_children.each do |node|
  case node.kind
  when .macro_def?
    if name = node.field_text(Syntax::Field::Name)
      macros[name] = node
    end
  when .macro_statement?, .macro_begin?, .macro_if?, .macro_unless?, .macro_for?, .macro_expression?
    line = node.lines[0].to_i
    case_id = case_tags[line - 1]? || case_tags[line]?
    buf = IO::Memory.new
    res = Macros::Expander.new(expander_host, stdout_io: buf)
      .expand_inline_with_spans(node, full_path, fid, vars: {} of String => Macros::Value)
    if res.ok?
      STDOUT << buf.to_s
    else
      emit_failure(case_id, line + 1, res.failure.try(&.message) || "failed")
    end
  when .call?, .identifier?
    name = if node.kind.call?
             node.field_text(Syntax::Field::Method) || node.named_child(0).try(&.text)
           else
             node.text
           end
    next unless name && (mdef = macros[name]?)
    line = node.lines[0].to_i
    case_id = case_tags[line - 1]? || case_tags[line]?
    buf = IO::Memory.new
    res = Macros::Expander.new(expander_host, stdout_io: buf)
      .expand(mdef, node, full_path)
    if res.ok?
      STDOUT << buf.to_s
    else
      emit_failure(case_id, line + 1, res.failure.try(&.message) || "failed")
    end
  end
end
