# Evaluates every top-level inline macro (`{% ... %}`), call to a
# top-level `macro` definition, and `Module[...]` index-style macro call
# in FILE.cr through `Macros::Expander` with `stdout_io` capture. Each
# top-level case runs independently so a single `Macros::Failed` does not
# abort the batch.
#
#   bin/probes/macro_eval_batch FILE.cr
#
# When a top-level statement is immediately preceded by `# CASE:<id>` and
# fails evaluation, prints `@CASE\t<id>\tFAIL\t<reason>` (or
# `@CASE\t<id>\tCST_ERROR\t<reason>` if the CST itself contains ERROR/MISSING).
require "../../src/clear_ls"

include ClearLS

::Log.setup(:error, backend: ::Log::IOBackend.new(STDERR))

path = ARGV[0]? || abort "usage: macro_eval_batch FILE.cr"
full_path = File.expand_path(path)
text = File.read(full_path)

class BatchRunner
  MAX_DEPTH = 4

  @macros = {} of String => Syntax::Node
  @index_macros = {} of String => Syntax::Node
  @expander_host = Macros::Host.new
  @parser = Syntax::Parser.new
  @next_fid = 1_u32
  @trees = [] of Syntax::Tree

  def run_file(text : String, full_path : String) : Nil
    lines = text.split('\n')
    case_tags = {} of Int32 => String
    case_lines = [] of {Int32, String}
    lines.each_with_index do |line, idx|
      if m = line.match(/\A\s*#\s*CASE:(\S+)/)
        case_tags[idx] = m[1]
        case_lines << {idx, m[1]}
      end
    end
    seen = run_source(text, full_path, case_tags, 0)

    # When an earlier CST ERROR swallows later `# CASE:<id>` lines during
    # error recovery, re-parse each missed case in isolation so a single
    # grammar error never cascades to unrelated cases.
    case_lines.each_with_index do |(tag_line, cid), ci|
      next if seen.includes?(cid)
      next_line = ci + 1 < case_lines.size ? case_lines[ci + 1][0] : lines.size
      slice = lines[(tag_line + 1)...next_line].join('\n')
      run_isolated_case(cid, slice, full_path)
    end
  end

  private def run_isolated_case(case_id : String, slice : String, full_path : String) : Nil
    tree = @parser.parse(slice)
    @trees << tree
    if tree.root.has_error?
      emit_tag(case_id, "CST_ERROR", "CST parse error in isolated case")
      return
    end
    fid = FileId.new(@next_fid)
    @next_fid += 1_u32
    ran = false
    tree.root.named_children.each do |node|
      next if node.kind.comment?
      ran = true
      dispatch_node(node, full_path, fid, case_id, node.lines[0].to_i, 0)
    end
    emit_tag(case_id, "CST_ERROR", "empty or unparseable case") unless ran
  end

  private def run_source(text : String, full_path : String, case_tags : Hash(Int32, String), depth : Int32) : Set(String)
    seen_cases = Set(String).new
    return seen_cases if depth > MAX_DEPTH
    tree = @parser.parse(text)
    @trees << tree
    fid = FileId.new(@next_fid)
    @next_fid += 1_u32

    tree.root.named_children.each do |node|
      line = node.lines[0].to_i
      case_id = depth == 0 ? (case_tags[line - 1]? || case_tags[line]?) : nil
      seen_cases.add(case_id) if case_id
      dispatch_node(node, full_path, fid, case_id, line, depth)
    end
    seen_cases
  end

  private def dispatch_node(node : Syntax::Node, full_path : String, fid : FileId, case_id : String?, line : Int32, depth : Int32) : Nil
    case node.kind
    when .macro_def?
      if name = node.field_text(Syntax::Field::Name)
        @macros[name] = node
      end
    when .module_def?
      if mod_name = node.field_text(Syntax::Field::Name)
        register_module_macros(mod_name, node)
      end
    when .macro_statement?, .macro_begin?, .macro_if?, .macro_unless?, .macro_for?, .macro_expression?
      if node.has_error? && case_id
        emit_tag(case_id, "CST_ERROR", "CST parse error in inline macro")
        return
      end
      buf = IO::Memory.new
      res = Macros::Expander.new(@expander_host, stdout_io: buf)
        .expand_inline_with_spans(node, full_path, fid, vars: {} of String => Macros::Value)
      if res.ok?
        STDOUT << buf.to_s
        expanded = res.text || ""
        run_source(expanded, full_path, {} of Int32 => String, depth + 1) unless expanded.strip.empty?
      else
        emit_failure(case_id, line + 1, res.failure.try(&.message) || "failed")
      end
    when .call?, .identifier?
      name = if node.kind.call?
               node.field_text(Syntax::Field::Method) || node.named_child(0).try(&.text)
             else
               node.text
             end
      unless name && (mdef = @macros[name]?)
        if node.has_error? && case_id
          emit_tag(case_id, "CST_ERROR", "CST parse error at call site")
        end
        return
      end
      if node.has_error? && case_id
        emit_tag(case_id, "CST_ERROR", "CST parse error in macro call")
        return
      end
      expand_and_recurse(mdef, node, full_path, case_id, line, depth)
    when .index_call?
      recv = node.field_text(Syntax::Field::Receiver) || node.named_child(0).try(&.text)
      return unless recv && (mdef = @index_macros[recv]?)
      if node.has_error? && case_id
        emit_tag(case_id, "CST_ERROR", "CST parse error in index macro call")
        return
      end
      expand_and_recurse(mdef, node, full_path, case_id, line, depth)
    else
      if case_id && (node.error? || node.has_error?)
        emit_tag(case_id, "CST_ERROR", "CST parse error (#{node.type})")
      end
    end
  end

  private def register_module_macros(mod_name : String, mod_node : Syntax::Node) : Nil
    body = mod_node.field(Syntax::Field::Body) || return
    body.named_children.each do |c|
      next unless c.kind.macro_def?
      if name = c.field_text(Syntax::Field::Name)
        if name == "[]"
          @index_macros[mod_name] = c
        end
      end
    end
  end

  private def expand_and_recurse(mdef : Syntax::Node, node : Syntax::Node, full_path : String, case_id : String?, line : Int32, depth : Int32) : Nil
    buf = IO::Memory.new
    res = Macros::Expander.new(@expander_host, stdout_io: buf)
      .expand(mdef, node, full_path)
    if res.ok?
      STDOUT << buf.to_s
      expanded = res.text || ""
      run_source(expanded, full_path, {} of Int32 => String, depth + 1) unless expanded.strip.empty?
    else
      emit_failure(case_id, line + 1, res.failure.try(&.message) || "failed")
    end
  end

  private def emit_tag(case_id : String, tag : String, msg : String) : Nil
    clean = msg.gsub(/[\r\n\t]+/, " ").strip
    puts "@CASE\t#{case_id}\t#{tag}\t#{clean}"
  end

  private def emit_failure(case_id : String?, line : Int32, msg : String) : Nil
    clean = msg.gsub(/[\r\n\t]+/, " ").strip
    if id = case_id
      puts "@CASE\t#{id}\tFAIL\t#{clean}"
    else
      puts "@LINE\t#{line}\tFAIL\t#{clean}"
    end
  end
end

BatchRunner.new.run_file(text, full_path)
