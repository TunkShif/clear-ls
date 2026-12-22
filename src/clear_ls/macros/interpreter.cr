require "semantic_version"
require "./span_map"
require "./value"
require "./convert"
require "./methods"

module ClearLS::Macros
  # Caller-side context. Stage 1 defaults; stage 2/3 subclass it.
  class Host
    # `@type`; nil → the expansion fails (stage 3 returns a TypeNode).
    def at_type : Value?
      nil
    end

    # `@top_level`; nil → the expansion fails.
    def at_top_level : Value?
      nil
    end

    # `flag?(:x)`; nil → fail.
    def flag?(name : String) : Bool?
      nil
    end

    # Whether a bare identifier argument is a caller local (compiler's
    # var_scopes: a local becomes `Var`, otherwise a `Call`).
    def local?(name : String) : Bool
      false
    end

    # Paths in macro code (`Foo`, `T`, `A::B`, `Foo(T)`), resolved from
    # the expansion scope. A `TypeRef` becomes a `TypeNodeV`; a
    # `Syntax::Node` is a constant's value expression, converted by the
    # interpreter; nil fails the expansion (`resolve?` gets nil).
    def resolve_path(text : String) : TypeRef | Value | Syntax::Node | Nil
      nil
    end

    # `Crystal::VERSION` in macro code; nil → fail.
    def crystal_version : String?
      nil
    end
  end

  record Failure, message : String, range : TextRange?, in_caller : Bool

  record Result, text : String?, failure : Failure?, skipped_file : Bool = false do
    def ok? : Bool
      !text.nil?
    end

    def skipped_file? : Bool
      skipped_file
    end
  end

  record SpanResult, text : String?, span_map : SpanMap?, failure : Failure?, skipped_file : Bool = false do
    def ok? : Bool
      !text.nil?
    end

    def skipped_file? : Bool
      skipped_file
    end
  end

  class Expander
    def initialize(@host : Host = Host.new, *, @step_limit = 100_000, @max_output = 256 * 1024, @stdout_io : IO? = nil)
    end

    # *call*: the caller's call CST node (`call`, `index_call` like `Di[X]`
    # whose args are direct children, a bare `identifier` call). Its
    # file/line give `__FILE__`/`__LINE__` defaults.
    def expand(macro_def : Syntax::Node, call : Syntax::Node, file : String, *, caller_host : Host? = nil) : Result
      interp : Interpreter? = nil
      begin
        interp = Interpreter.new(@host, call, file, @step_limit, @max_output, caller_host: caller_host, stdout_io: @stdout_io)
        Result.new(text: interp.run(macro_def), failure: nil)
      rescue SkipFile
        Result.new(text: interp.not_nil!.current_output, failure: nil, skipped_file: true)
      rescue f : Failed
        Result.new(text: nil, failure: Failure.new(f.message || "expansion failed", f.range, f.in_caller))
      rescue ex : Exception
        Result.new(text: nil, failure: Failure.new("internal error: #{ex.class.name}: #{ex.message}", nil, false))
      end
    end

    def expand_with_spans(macro_def : Syntax::Node, call : Syntax::Node, file : String, call_file : FileId, macro_file : FileId = call_file, *, caller_host : Host? = nil) : SpanResult
      recorder : SpanRecorder? = nil
      interp : Interpreter? = nil
      begin
        recorder = SpanRecorder.new
        interp = Interpreter.new(@host, call, file, @step_limit, @max_output, recorder: recorder, call_file: call_file, macro_file: macro_file, caller_host: caller_host, stdout_io: @stdout_io)
        text = interp.run(macro_def)
        SpanResult.new(text: text, span_map: recorder.finish(call_file, call.range), failure: nil)
      rescue SkipFile
        SpanResult.new(text: interp.not_nil!.current_output, span_map: recorder.not_nil!.finish(call_file, call.range), failure: nil, skipped_file: true)
      rescue f : Failed
        SpanResult.new(text: nil, span_map: nil, failure: Failure.new(f.message || "expansion failed", f.range, f.in_caller))
      rescue ex : Exception
        SpanResult.new(text: nil, span_map: nil, failure: Failure.new("internal error: #{ex.class.name}: #{ex.message}", nil, false))
      end
    end

    # Expands one inline macro node (`{% %}`, `{{ }}`, `{% for %}`,
    # `{% if %}`, `{% begin %}`). *vars* is the scope's macro variables:
    # assignments persist into later calls on the same hash. A failed
    # expansion restores *vars*; `skip_file` keeps them.
    def expand_inline_with_spans(
      node : Syntax::Node,
      file : String,
      source_file : FileId,
      *,
      vars : Hash(String, Value)? = nil,
    ) : SpanResult
      recorder : SpanRecorder? = nil
      interp : Interpreter? = nil
      saved = vars.try(&.dup)
      begin
        recorder = SpanRecorder.new
        interp = Interpreter.new(@host, node, file, @step_limit, @max_output,
          recorder: recorder, call_file: source_file, macro_file: source_file, vars: vars, stdout_io: @stdout_io)
        text = interp.run_inline(node)
        SpanResult.new(text: text, span_map: recorder.finish(source_file, node.range), failure: nil, skipped_file: false)
      rescue SkipFile
        SpanResult.new(text: interp.not_nil!.current_output, span_map: recorder.not_nil!.finish(source_file, node.range), failure: nil, skipped_file: true)
      rescue f : Failed
        restore_vars(vars, saved)
        SpanResult.new(text: nil, span_map: nil, failure: Failure.new(f.message || "expansion failed", f.range, f.in_caller))
      rescue ex : Exception
        restore_vars(vars, saved)
        SpanResult.new(text: nil, span_map: nil, failure: Failure.new("internal error: #{ex.class.name}: #{ex.message}", nil, false))
      end
    end

    # Expands a hook macro (`inherited`, `included`, `extended`,
    # `method_added`, `finished`). *trigger_node* is the declaration that
    # fired the hook, or nil for `finished` (the macro def stands in so
    # `@call` and `__LINE__` stay defined). *args* is empty except for
    # `method_added`, which receives the `Def` node.
    def expand_hook_with_spans(
      macro_def : Syntax::Node,
      trigger_node : Syntax::Node?,
      file : String,
      trigger_file : FileId,
      trigger_range : TextRange,
      macro_file : FileId = trigger_file,
      *,
      args : Array(Value) = [] of Value,
    ) : SpanResult
      recorder : SpanRecorder? = nil
      interp : Interpreter? = nil
      anchor = trigger_node || macro_def
      begin
        recorder = SpanRecorder.new
        interp = Interpreter.new(@host, anchor, file, @step_limit, @max_output,
          recorder: recorder, call_file: trigger_file, macro_file: macro_file, stdout_io: @stdout_io)
        text = interp.run_hook(macro_def, args)
        SpanResult.new(text: text, span_map: recorder.finish(trigger_file, trigger_range), failure: nil, skipped_file: false)
      rescue SkipFile
        SpanResult.new(text: interp.not_nil!.current_output, span_map: recorder.not_nil!.finish(trigger_file, trigger_range), failure: nil, skipped_file: true)
      rescue f : Failed
        SpanResult.new(text: nil, span_map: nil, failure: Failure.new(f.message || "expansion failed", f.range, f.in_caller))
      rescue ex : Exception
        SpanResult.new(text: nil, span_map: nil, failure: Failure.new("internal error: #{ex.class.name}: #{ex.message}", nil, false))
      end
    end

    private def restore_vars(vars : Hash(String, Value)?, saved : Hash(String, Value)?) : Nil
      return unless vars && saved
      vars.clear
      saved.each { |key, value| vars[key] = value }
    end
  end

  # `{% skip_file %}` — caught by `Expander`, which keeps text written so far.
  class SkipFile < Exception
  end

  # A `do ... end` / `{ |x| ... }` block attached to a macro call or a
  # method call inside macro code. `&.expr` shorthand stores the inner
  # implicit-object expression in `implicit_node` instead of a body.
  struct CallBlock
    getter params : Array(String)
    getter splat_index : Int32?
    getter body : Syntax::Node?
    getter implicit_node : Syntax::Node?
    getter yield_range : TextRange?

    def initialize(@params : Array(String), @splat_index : Int32?, @body : Syntax::Node?, @implicit_node : Syntax::Node? = nil, @yield_range : TextRange? = nil)
    end
  end

  class Interpreter
    # `Crystal::VERSION` paths resolved through `Host#crystal_version`.
    VERSION_PATHS       = {"::Crystal::VERSION", "Crystal::VERSION"}
    MAX_COLLECTION_SIZE = 100_000

    # Formats a macro value without building a string larger than the
    # remaining output budget. Raises `Failed` before the buffer grows
    # past *limit*.
    class BoundedOutput < IO
      def initialize(limit : Int64, @max_output : Int32)
        @limit = limit < 0 ? 0_i64 : limit
        @mem = IO::Memory.new
        @written = 0_i64
      end

      def read(slice : Bytes) : Int32
        @mem.read(slice)
      end

      def write(slice : Bytes) : Nil
        if @written + slice.size > @limit
          raise Failed.new("macro expansion exceeded #{@max_output} bytes")
        end
        @mem.write(slice)
        @written += slice.size
      end

      def to_s : String
        @mem.to_s
      end
    end

    @fresh = {} of String => String
    @temp_counter = 0
    @steps = 0
    @io : IO::Memory
    @call_block : CallBlock?
    @call_block_range : TextRange? = nil
    @implicit_obj : Value? = nil
    @converter : Converter
    @parser = Syntax::Parser.new
    @recorder : SpanRecorder?
    @call_file : FileId
    @macro_file : FileId
    @macro_range : TextRange = TextRange.empty(0_u32)

    getter host : Host
    getter call : Syntax::Node
    getter file : String
    getter line : Int32
    getter max_output : Int32
    getter steps : Int32

    def initialize(@host : Host, @call : Syntax::Node, @file : String, @step_limit : Int32, @max_output : Int32,
                   *, @recorder : SpanRecorder? = nil, call_file : FileId = FileId.new(0_u32), macro_file : FileId = call_file,
                   vars : Hash(String, Value)? = nil, @caller_host : Host? = nil, @stdout_io : IO? = nil)
      @call_file = call_file
      @macro_file = macro_file
      @io = IO::Memory.new
      @line = @call.lines[0].to_i + 1
      @converter = Converter.new(@host, @file, @line)
      # Share the caller's hash so `{% x = 1 %}` is visible to the next
      # inline expansion in the same scope. Do not dup.
      @vars = vars || {} of String => Value
    end

    def run(macro_def : Syntax::Node) : String
      @macro_range = macro_def.range
      bind(macro_def)
      write_macro_def_body(macro_def)
      @io.to_s
    end

    def current_output : String
      @io.to_s
    end

    # One inline macro node, outside a `macro` definition.
    def run_inline(node : Syntax::Node) : String
      @macro_range = node.range
      case node.kind
      when .macro_for?
        emit_for(node)
      when .macro_if?, .macro_unless?
        emit_if(node)
      when .macro_expression?
        emit_expression(node)
      when .macro_statement?
        node.named_children.each { |s| exec_stmt(s) }
      when .macro_begin?
        node.field(Syntax::Field::Body).try { |b| write_body(b) }
      else
        fail!("unsupported inline macro node #{node.type}", node)
      end
      @io.to_s
    end

    # A hook macro body. *args* are already macro values (not call-site nodes).
    def run_hook(macro_def : Syntax::Node, args : Array(Value)) : String
      @macro_range = macro_def.range
      bind_hook_args(macro_def, args)
      write_macro_def_body(macro_def)
      @io.to_s
    end

    def from_caller?(node : Syntax::Node) : Bool
      node.tree.same?(@call.tree) && @call.range.covers?(node.range)
    end

    def fail!(message : String, node : Syntax::Node? = nil, in_caller : Bool = false) : NoReturn
      raise Failed.new(message, node.try(&.range), in_caller)
    end

    def step!(node : Syntax::Node? = nil) : Nil
      @steps += 1
      fail!("macro expansion exceeded #{@steps} steps (possible infinite loop)", node) if @steps > @step_limit
    end

    private def format_value(v : Value, limit : Int64 = @max_output.to_i64) : String
      buf = BoundedOutput.new(limit, @max_output)
      v.macro_to_s(buf)
      buf.to_s
    end

    private def check_string_size(text : String) : String
      fail!("macro expansion exceeded #{@max_output} bytes") if text.bytesize > @max_output
      text
    end

    def write(text : String, kind : SpanKind = SpanKind::CallSite, file : FileId? = nil, src_range : TextRange? = nil, from_yield : Bool = false) : Nil
      if @io.size.to_i64 + text.bytesize.to_i64 > @max_output
        fail!("macro expansion exceeded #{@max_output} bytes")
      end
      if rec = @recorder
        out_start = @io.size.to_u32
        @io << text
        out_end = @io.size.to_u32
        if out_end > out_start
          f = file || (kind.macro_def? ? @macro_file : @call_file)
          r = src_range || (kind.macro_def? ? @macro_range : @call.range)
          rec.record(out_start, out_end, f, r.start, r.end, kind, from_yield: from_yield)
        end
      else
        @io << text
      end
    end

    def convert(node : Syntax::Node) : Value
      @converter.convert(node)
    end

    def lookup_var(name : String, node : Syntax::Node) : Value?
      @vars[name]?
    end

    def set_var(name : String, value : Value) : Nil
      @vars[name] = value
    end

    def delete_var(name : String) : Nil
      @vars.delete(name)
    end

    def call_block : CallBlock?
      @call_block
    end

    # ------------------------------------------------------------------
    # Argument binding (compiler Macro#matches? + Splat.match semantics)
    # ------------------------------------------------------------------

    private struct Param
      getter name : String
      getter extern_name : String
      getter default : Syntax::Node?

      def initialize(@name, @extern_name, @default)
      end
    end

    private def bind(macro_def : Syntax::Node) : Nil
      params_node = macro_def.field(Syntax::Field::Params)
      pre_splat = [] of Param
      post_splat = [] of Param
      splat_name : String? = nil
      splat_extern_name : String? = nil
      saw_splat = false
      double_name : String? = nil
      block_name : String? = nil

      (params_node.try(&.named_children) || [] of Syntax::Node).each do |p|
        case p.kind
        when .param?
          name = p.field_text(Syntax::Field::Name) || p.named_child(0).try(&.text) || "_"
          ext = p.field_text(Syntax::Field::ExternName) || name
          default = p.field(Syntax::Field::Default)
          param = Param.new(name, ext, default)
          saw_splat ? post_splat << param : pre_splat << param
        when .splat_param?
          saw_splat = true
          splat_name = p.field_text(Syntax::Field::Name)
          splat_extern_name = p.field_text(Syntax::Field::ExternName)
        when .double_splat_param?
          double_name = p.named_children.find(&.kind.identifier?).try(&.text)
        when .block_param?
          block_name = p.named_children.find(&.kind.identifier?).try(&.text)
        end
      end

      # Fail closed if the call's arguments contain parse errors (e.g.
      # keyword named-argument keys like `m(as: 3)` or `m as: 3` that
      # recover as ERROR nodes). Ignore errors isolated inside the
      # receiver, method name, or block body.
      if @call.has_error?
        recv_node = @call.field(Syntax::Field::Receiver)
        meth_node = @call.field(Syntax::Field::Method)
        blk_node = @call.field(Syntax::Field::Block)
        if @call.error? || @call.children.any? { |c| c != recv_node && c != meth_node && c != blk_node && c.has_error? }
          fail!("cannot expand macro (parse error in call arguments)", @call, in_caller: true)
        end
      end

      # Caller arguments.
      positional = [] of Syntax::Node
      named = [] of {String, Syntax::Node}
      block_node : Syntax::Node? = nil

      if @call.kind.identifier?
        # bare `m` call: no args
      elsif @call.kind.index_call?
        index_call_args(@call).each do |c|
          next if c.kind.comment?
          c.kind.named_expr? ? named << {Converter.named_key(c), Converter.named_value(c)} : positional << c
        end
      else
        if args_node = @call.field(Syntax::Field::Arguments)
          args_node.named_children.each do |c|
            next if c.kind.comment?
            c.kind.named_expr? ? named << {Converter.named_key(c), Converter.named_value(c)} : positional << c
          end
        else
          # `m x, y` command-style call: non-method named children are args
          @call.named_children.each do |c|
            next if c.kind.comment?
            next if c == @call.field(Syntax::Field::Method) || c == @call.field(Syntax::Field::Receiver) || c == @call.field(Syntax::Field::Block)
            c.kind.named_expr? ? named << {Converter.named_key(c), Converter.named_value(c)} : positional << c
          end
        end
        block_node = @call.field(Syntax::Field::Block)
      end

      if entry = named.find { |(key, _)| key == splat_name || key == splat_extern_name }
        fail!("named argument '#{entry[0]}' targets a splat parameter", @call, in_caller: true)
      end

      if block_node
        @call_block = make_block(block_node)
        @call_block_range = block_node.range
      end

      # Positional binding.
      ai = 0
      pre_splat.each do |param|
        if ai < positional.size
          # `m(1, x: 2)` with `macro m(x, **opts)` is an error in Crystal,
          # even though `**opts` could otherwise absorb the named arg.
          if named.any? { |(k, _)| k == param.extern_name }
            fail!("argument for parameter '#{param.extern_name}' already specified", @call, in_caller: true)
          end
          @vars[param.name] = convert_arg(positional[ai])
          ai += 1
        elsif (entry = named.find { |(k, _)| k == param.extern_name })
          named.delete(entry)
          @vars[param.name] = convert_arg(entry[1])
        elsif default = param.default
          @vars[param.name] = convert_default(default)
        else
          fail!("wrong number of arguments (expected #{pre_splat.size}+, got #{positional.size})", @call, in_caller: true)
        end
      end

      if splat_name
        @vars[splat_name] = TupV.new(positional[ai..].map { |a| convert_arg(a) })
        ai = positional.size
      elsif ai < positional.size
        fail!("wrong number of arguments (expected #{pre_splat.size}, got #{positional.size})", @call, in_caller: true)
      end

      # Post-splat params: named args or defaults only.
      post_splat.each do |param|
        if (entry = named.find { |(k, _)| k == param.extern_name })
          named.delete(entry)
          @vars[param.name] = convert_arg(entry[1])
        elsif default = param.default
          @vars[param.name] = convert_default(default)
        else
          fail!("missing argument #{param.extern_name}", @call, in_caller: true)
        end
      end

      # Leftover named args → double splat, else error.
      if double_name
        @vars[double_name] = NTupV.new(named.map { |e| NamedV.new(e[0], convert_arg(e[1])) })
      elsif !named.empty?
        fail!("no parameter named '#{named.first[0]}'", @call, in_caller: true)
      end

      if block_name
        @vars[block_name] = block_node ? NodeV.new(block_node, "Block") : NopV.new.as(Value)
      end
    end

    private def convert_arg(node : Syntax::Node) : Value
      return convert(node) unless node.text.includes?("{{")

      case node.kind
      when .macro_expression?
        inner = node.named_child(0) || fail!("empty MacroExpression", node, in_caller: true)
        # Evaluate call-site `{{ ... }}` in a fresh sub-interpreter bound to the
        # caller's scope (`@caller_host || @host`), isolated from callee params.
        sub = Interpreter.new(@caller_host || @host, @call, @file, @step_limit - @steps, @max_output)
        val = sub.eval(inner)
        @steps += sub.steps
        fail!("macro expansion exceeded #{@steps} steps (possible infinite loop)", node) if @steps > @step_limit
        val
      when .array_node?
        of_node = node.field(Syntax::Field::Of)
        of_val : Value? = if of_node
          convert_arg(of_node)
        elsif node.text.starts_with?("%i")
          PathV.new(["Symbol"], global: true)
        elsif node.text.starts_with?("%w")
          PathV.new(["String"], global: true)
        end
        ArrV.new(node.named_children.reject { |c| c == of_node }.map { |c| convert_arg(c) }, of_val)
      when .tuple_node?
        TupV.new(node.named_children.map { |c| convert_arg(c) })
      when .hash_node?
        entries = [] of PairV
        of_key = node.field(Syntax::Field::OfKey)
        of_value = node.field(Syntax::Field::OfValue)
        node.named_children.each do |entry|
          next if entry == of_key || entry == of_value
          if entry.kind.hash_entry?
            entries << PairV.new(convert_arg(entry.named_child(0).not_nil!), convert_arg(entry.named_child(1).not_nil!))
          else
            entries << PairV.new(convert_arg(entry), NilV.new.as(Value))
          end
        end
        of = of_key && of_value ? PairV.new(convert_arg(of_key), convert_arg(of_value)) : nil
        HashV.new(entries, of)
      when .named_tuple?
        entries = [] of NamedV
        node.named_children.each do |entry|
          next unless entry.kind.named_expr?
          entries << NamedV.new(Converter.named_key(entry), convert_arg(Converter.named_value(entry)))
        end
        NTupV.new(entries)
      when .range_node?
        from = node.field(Syntax::Field::Begin)
        to = node.field(Syntax::Field::End)
        f : Value = from ? convert_arg(from) : NopV.new
        t : Value = to ? convert_arg(to) : NopV.new
        RangeV.new(f, t, node.text.includes?("..."))
      else
        convert(node)
      end
    end

    private def convert_default(node : Syntax::Node) : Value
      # Magic constants take the call site (compiler expands them there).
      convert(node)
    end

    # Hook arguments are already macro values. Positional binding matches
    # `bind`, including defaults, `*splat`, `**double_splat`, and `&block`.
    # Hooks pass no named args and no block, so `**opts` is `{}` and `&block` is `Nop`.
    private def bind_hook_args(macro_def : Syntax::Node, args : Array(Value)) : Nil
      params_node = macro_def.field(Syntax::Field::Params)
      pre_splat = [] of Param
      post_splat = [] of Param
      splat_name : String? = nil
      has_splat = false
      double_name : String? = nil
      block_name : String? = nil

      (params_node.try(&.named_children) || [] of Syntax::Node).each do |p|
        case p.kind
        when .param?
          name = p.field_text(Syntax::Field::Name) || p.named_child(0).try(&.text) || "_"
          ext = p.field_text(Syntax::Field::ExternName) || name
          default = p.field(Syntax::Field::Default)
          param = Param.new(name, ext, default)
          has_splat ? post_splat << param : pre_splat << param
        when .splat_param?
          has_splat = true
          splat_name = p.named_children.find(&.kind.identifier?).try(&.text)
        when .double_splat_param?
          double_name = p.named_children.find(&.kind.identifier?).try(&.text)
        when .block_param?
          block_name = p.named_children.find(&.kind.identifier?).try(&.text)
        end
      end

      ai = 0
      pre_splat.each do |param|
        if ai < args.size
          @vars[param.name] = args[ai]
          ai += 1
        elsif default = param.default
          @vars[param.name] = convert_default(default)
        else
          fail!("wrong number of arguments (expected #{pre_splat.size}+, got #{args.size})", macro_def)
        end
      end

      if has_splat
        @vars[splat_name] = TupV.new(args[ai..]) if splat_name
        ai = args.size
      elsif ai < args.size
        fail!("wrong number of arguments (expected #{pre_splat.size}, got #{args.size})", macro_def)
      end

      post_splat.each do |param|
        if default = param.default
          @vars[param.name] = convert_default(default)
        else
          fail!("missing argument #{param.extern_name}", macro_def)
        end
      end

      if double_name
        @vars[double_name] = NTupV.new([] of NamedV)
      end

      if block_name
        @vars[block_name] = NopV.new.as(Value)
      end
    end

    private def make_block(node : Syntax::Node) : CallBlock
      params = [] of String
      splat_index : Int32? = nil
      body : Syntax::Node? = nil
      first_comment_start : UInt32? = nil
      node.raw_named_children.each do |c|
        case c.kind
        when .block_param?
          params << (c.field_text(Syntax::Field::Name) || c.text.lchop('|'))
        when .param_list?
          c.named_children.each do |p|
            next if p.kind.comment?
            if p.kind.splat_param?
              splat_index = params.size
              params << (p.named_children.find(&.kind.identifier?).try(&.text) || "*")
            else
              params << (p.field_text(Syntax::Field::Name) || p.named_child(0).try(&.text) || "_")
            end
          end
        when .comment?
          # In tree-sitter-crystal, leading comments before the first
          # statement inside `do ... end` attach as sibling children of
          # `block` before `expressions`. Keep them in `yield_range` so
          # doc comments on the first yielded declaration are preserved.
          first_comment_start ||= c.start_byte if body.nil?
        else
          body ||= c if c.kind.expressions? || c.kind.begin?
        end
      end
      body ||= node.field(Syntax::Field::Body)
      yield_range = if b = body
                      start_byte = first_comment_start && first_comment_start < b.start_byte ? first_comment_start : b.start_byte
                      TextRange.new(start_byte, b.end_byte)
                    end
      CallBlock.new(params, splat_index, body, yield_range: yield_range)
    end

    # ------------------------------------------------------------------
    # Body writer: emits expansion text
    # ------------------------------------------------------------------

    private MACRO_NODES = Set{
      Syntax::Kind::MacroExpression, Syntax::Kind::MacroStatement,
      Syntax::Kind::MacroIf, Syntax::Kind::MacroUnless, Syntax::Kind::MacroElsif,
      Syntax::Kind::MacroElse, Syntax::Kind::MacroFor, Syntax::Kind::MacroBegin,
      Syntax::Kind::MacroVerbatim, Syntax::Kind::MacroVar,
    }

    private def leading_body_comments(macro_def : Syntax::Node, body : Syntax::Node?) : {UInt32, Array(Syntax::Node)}?
      # Macros with `(...)` or `;` enter macro body mode right after `)` / `;`,
      # so leading body comments already live inside `body` (and any direct
      # comment child belongs inside multiline parameters).
      return nil if macro_def.children.any? { |c| !c.named? && (c.type == ")" || c.type == ";") }
      name = macro_def.field(Syntax::Field::Name) || return nil
      bytes = macro_def.tree.text.to_slice
      limit = macro_def.end_byte.to_i
      i = name.end_byte.to_i
      while i < limit && bytes[i] != '\n'.ord
        i += 1
      end
      return nil if i >= limit
      sig_end = (i + 1).to_u32
      body_start = body.try(&.start_byte)
      comments = macro_def.children.select do |c|
        c.kind.comment? && c.start_byte >= sig_end && (body_start.nil? || c.end_byte <= body_start)
      end
      return nil if comments.empty?
      {sig_end, comments}
    end

    # Parameterless macros without `;` stay in normal Crystal mode until the
    # first body token, so leading `#` lines attach to `macro_def` as `comment`
    # siblings before `body`. Emit them (after the header line) ahead of `body`.
    private def write_macro_def_body(macro_def : Syntax::Node) : Nil
      body = macro_def.field(Syntax::Field::Body)
      if leading = leading_body_comments(macro_def, body)
        sig_end, comments = leading
        text = macro_def.tree.text
        if comments[0].start_byte > sig_end
          gap = TextRange.new(sig_end, comments[0].start_byte)
          write(text.byte_slice(gap.start, gap.size), SpanKind::MacroDef, @macro_file, gap)
        end
        comments.each_with_index do |c, idx|
          step!(c)
          emit_spliced(c)
          next_start = idx + 1 < comments.size ? comments[idx + 1].start_byte : body.try(&.start_byte)
          if next_start && next_start > c.end_byte
            gap = TextRange.new(c.end_byte, next_start)
            write(text.byte_slice(gap.start, gap.size), SpanKind::MacroDef, @macro_file, gap)
          elsif next_start.nil?
            write("\n", SpanKind::MacroDef, @macro_file, c.range)
          end
        end
      end
      write_body(body) if body
    end

    private def write_body(body : Syntax::Node) : Nil
      children = body.raw_named_children
      # Precompute escapes: a macro node right after macro_content whose
      # text ends with `\` is escaped (grammar gap C3).
      strip_backslash = Set(Int32).new
      escaped = Set(Int32).new
      children.each_with_index do |c, i|
        next if i == 0
        if MACRO_NODES.includes?(c.kind)
          prev = children[i - 1]
          if prev.kind.macro_content? && content_tail(prev).ends_with?('\\')
            strip_backslash << i - 1
            escaped << i
          end
        end
      end

      i = 0
      while i < children.size
        c = children[i]
        step!(c)
        if c.has_error?
          fail!("cannot expand macro (parse error in body)", c)
        end
        case c.kind
        when .macro_content?
          # Coalesce adjacent contiguous `macro_content` siblings: tree-sitter
          # splits a string literal containing quoted inline macro tags (e.g.
          # `"{{"#".id}}"`) across multiple `macro_content` nodes at the inner `"`.
          run_end = i
          while run_end + 1 < children.size
            nxt = children[run_end + 1]
            break unless nxt.kind.macro_content? && !nxt.has_error? && nxt.start_byte == children[run_end].end_byte
            run_end += 1
            step!(nxt)
          end
          if run_end == i
            emit_content(c, strip_backslash: strip_backslash.includes?(i))
          else
            emit_content_run(children[i..run_end], strip_backslash: strip_backslash.includes?(run_end))
          end
          i = run_end + 1
          next
        when .macro_expression?
          if escaped.includes?(i)
            write_escaped_node(c)
          else
            emit_expression(c)
          end
        when .macro_statement?
          if escaped.includes?(i)
            write_escaped_node(c)
          else
            c.named_children.each { |s| exec_stmt(s) }
          end
        when .macro_if?, .macro_unless?
          if escaped.includes?(i)
            write_escaped_node(c)
          else
            emit_if(c)
          end
        when .macro_for?
          if escaped.includes?(i)
            write_escaped_node(c)
          else
            emit_for(c)
          end
        when .macro_begin?
          if escaped.includes?(i)
            write_escaped_node(c)
          else
            inner = c.field(Syntax::Field::Body)
            inner.try { |b| write_body(b) }
          end
        when .macro_verbatim?
          if inner = c.field(Syntax::Field::Body)
            write(inner.text, SpanKind::MacroDef, @macro_file, inner.range)
          end
        when .macro_var?
          write(fresh_name(c), SpanKind::CallSite, @call_file, @call.range)
        when .comment?
          emit_spliced(c)
          if (nxt = children[i + 1]?) && nxt.start_byte > c.end_byte
            gap = TextRange.new(c.end_byte, nxt.start_byte)
            write(c.tree.text.byte_slice(gap.start, gap.size), SpanKind::MacroDef, @macro_file, gap)
          elsif nxt.nil?
            write("\n", SpanKind::MacroDef, @macro_file, c.range)
          end
        else
          if MACRO_NODES.includes?(c.kind)
            write_escaped_node(c) if escaped.includes?(i)
          else
            fail!("unsupported macro body node #{c.type}", c)
          end
        end
        i += 1
      end
    end

    private def content_tail(node : Syntax::Node) : String
      children = node.named_children
      last = children.last?
      if last && last.kind.literal_content?
        last.text
      elsif children.empty?
        node.text
      else
        ""
      end
    end

    # Emits an escaped macro node (`\{% ... %}` / `\{{ ... }}`): keeps the
    # outer escaped directive literal (stripping `\` before escaped `{{`/`{%`)
    # while evaluating any unescaped nested `{{ ... }}` / `%var` inside it.
    private def write_escaped_node(node : Syntax::Node) : Nil
      tree_text = node.tree.text
      splices = [] of Syntax::Node
      node.walk do |c|
        next true if c == node
        if c.kind.macro_expression? || c.kind.macro_var?
          sb = c.start_byte.to_i
          preceded_by_bs = sb > 0 && tree_text.byte_at(sb - 1) == '\\'.ord
          unless preceded_by_bs
            splices << c
            next false
          end
        end
        true
      end

      eval_embedded = !node.kind.macro_expression?
      if splices.empty?
        write_verbatim_escaped(node.text, node.range, eval_embedded: eval_embedded)
        return
      end

      text = node.text
      base = node.start_byte.to_i
      limit = text.bytesize
      pos = 0
      splices.each do |s|
        s_start = clamp_byte(s.start_byte.to_i - base, limit)
        s_end = clamp_byte(s.end_byte.to_i - base, limit)
        next if s_start < pos
        if s_start > pos
          write_verbatim_escaped(text.byte_slice(pos, s_start - pos), node.range, eval_embedded: eval_embedded)
        end
        if s.kind.macro_expression?
          emit_expression(s)
        elsif s.kind.macro_var?
          write(fresh_name(s), SpanKind::CallSite, @call_file, @call.range)
        end
        pos = s_end
      end
      if pos < limit
        write_verbatim_escaped(text.byte_slice(pos, limit - pos), node.range, eval_embedded: eval_embedded)
      end
    end

    # Emits escaped macro node source: keeps text verbatim (removing `\`
    # immediately before `{{`/`{%`), and when *eval_embedded* is true (inside
    # escaped `\{% ... %}`), evaluates any unescaped `{{ ... }}` embedded inside
    # string/literal content (Tree-sitter keeps `{{ ... }}` inside a string
    # literal as `literal_content` rather than a `macro_expression`, whereas
    # Crystal's outer macro lexer still expands it).
    private def write_verbatim_escaped(text : String, range : TextRange? = nil, *, eval_embedded : Bool = false) : Nil
      unless eval_embedded && text.includes?("{{")
        write(text.gsub(/\\(?=\{\{|\{%)/, ""), SpanKind::MacroDef, @macro_file, range)
        return
      end

      bytes = text.bytesize
      i = 0
      seg_start = 0
      while i < bytes
        if text.byte_at(i) == '\\'.ord && i + 2 < bytes &&
           text.byte_at(i + 1) == '{'.ord &&
           (text.byte_at(i + 2) == '{'.ord || text.byte_at(i + 2) == '%'.ord)
          if i > seg_start
            write(text.byte_slice(seg_start, i - seg_start), SpanKind::MacroDef, @macro_file, range)
          end
          seg_start = i + 1
          i += 3
        elsif i + 1 < bytes && text.byte_at(i) == '{'.ord && text.byte_at(i + 1) == '{'.ord
          if close = find_escaped_macro_expr_end(text, i + 2)
            if i > seg_start
              write(text.byte_slice(seg_start, i - seg_start), SpanKind::MacroDef, @macro_file, range)
            end
            inner_src = text.byte_slice(i + 2, close - (i + 2))
            inner_tree = Syntax::Parser.new.parse(inner_src)
            if !inner_tree.root.has_error? && (expr = inner_tree.root.named_children.find { |c| !c.kind.comment? })
              emit_value(eval(expr))
            else
              write(text.byte_slice(i, close + 2 - i), SpanKind::MacroDef, @macro_file, range)
            end
            i = close + 2
            seg_start = i
          else
            i += 2
          end
        else
          i += 1
        end
      end
      if seg_start < bytes
        write(text.byte_slice(seg_start, bytes - seg_start), SpanKind::MacroDef, @macro_file, range)
      end
    end

    # Finds the byte offset of the closing `}}` for an embedded `{{ ... }}`
    # starting at *start* (right after `{{`), skipping quoted strings and
    # nested `{ ... }` pairs.
    private def find_escaped_macro_expr_end(text : String, start : Int32) : Int32?
      bytes = text.bytesize
      i = start
      depth = 0
      in_quote : UInt8? = nil
      while i < bytes
        b = text.byte_at(i)
        if q = in_quote
          if b == '\\'.ord
            i += 2
            next
          elsif b == q
            in_quote = nil
          end
          i += 1
        elsif b == '"'.ord || b == '\''.ord
          in_quote = b
          i += 1
        elsif b == '{'.ord
          depth += 1
          i += 1
        elsif b == '}'.ord
          if depth == 0 && i + 1 < bytes && text.byte_at(i + 1) == '}'.ord
            return i
          end
          depth -= 1 if depth > 0
          i += 1
        else
          i += 1
        end
      end
      nil
    end

    private def emit_content(node : Syntax::Node, strip_backslash : Bool = false) : Nil
      text = node.text
      text = text.byte_slice(0, text.bytesize - 1) if strip_backslash && text.ends_with?('\\')
      emit_spliced(node, text)
    end

    private def emit_content_run(nodes : Array(Syntax::Node), strip_backslash : Bool = false) : Nil
      first = nodes.first
      last = nodes.last
      range = TextRange.new(first.start_byte, last.end_byte)
      text = first.tree.text.byte_slice(range.start, range.size)
      text = text.byte_slice(0, text.bytesize - 1) if strip_backslash && text.ends_with?('\\')
      splices = [] of Syntax::Node
      nodes.each do |node|
        node.walk do |c|
          next true if c == node
          if c.kind.interpolation? || MACRO_NODES.includes?(c.kind)
            splices << c
            false
          else
            true
          end
        end
      end
      emit_spliced_range(range, text, splices, first)
    end

    # Emits *node*'s source text, splicing out the outermost macro
    # constructs anywhere inside it (`{{x}}`, `{% ... %}`, `%var`) by their
    # evaluation. `#{...}` interpolations stay verbatim except that macro
    # nodes inside them still expand (compiler behaviour, verified).
    # Byte offsets: `text[]` is character indexing, so a multibyte comment
    # or string before a splice (`# 日本語`, emoji) would corrupt the slice
    # or raise `IndexError`. `strip_backslash` may drop one trailing byte.
    private def emit_spliced(node : Syntax::Node, text : String? = nil) : Nil
      text ||= node.text
      splices = [] of Syntax::Node
      node.walk do |c|
        next true if c == node
        if c.kind.interpolation? || MACRO_NODES.includes?(c.kind)
          splices << c
          false
        else
          true
        end
      end
      emit_spliced_range(node.range, text, splices, node)
    end

    # Emits *text* (covering *range*), splicing out outer CST *splices* and
    # evaluating inline `{{`/`{%` escapes inside string literal content.
    # Scans UTF-8 bytes directly so byte offsets stay aligned with CST ranges.
    private def emit_spliced_range(range : TextRange, text : String, splices : Array(Syntax::Node), node : Syntax::Node) : Nil
      bytes = text.to_slice
      base = range.start
      limit = bytes.size
      splice_idx = 0
      i = 0
      start = 0

      while i < limit
        while splice_idx < splices.size && clamp_byte((splices[splice_idx].start_byte - base).to_i, limit) < i
          splice_idx += 1
        end
        if splice_idx < splices.size
          s = splices[splice_idx]
          s_start = clamp_byte((s.start_byte - base).to_i, limit)
          if i == s_start
            write(text.byte_slice(start, i - start), SpanKind::MacroDef, @macro_file, range) if i > start
            emit_splice(s)
            i = clamp_byte((s.end_byte - base).to_i, limit)
            start = i
            splice_idx += 1
            next
          end
        end

        b = bytes[i]
        if b == '\\'.ord && i + 2 < limit && bytes[i + 1] == '{'.ord && (bytes[i + 2] == '{'.ord || bytes[i + 2] == '%'.ord)
          write(text.byte_slice(start, i - start), SpanKind::MacroDef, @macro_file, range) if i > start
          write(text.byte_slice(i + 1, 2), SpanKind::MacroDef, @macro_file, range)
          i += 3
          start = i
          next
        end
        if b == '{'.ord && i + 1 < limit && (bytes[i + 1] == '{'.ord || bytes[i + 1] == '%'.ord)
          expr = bytes[i + 1] == '{'.ord
          write(text.byte_slice(start, i - start), SpanKind::MacroDef, @macro_file, range) if i > start
          close = find_tag_close(bytes, i + 2, expr)
          fail!("unterminated #{(expr ? "{{" : "{%")} in macro content", node) unless close
          inner = text.byte_slice(i + 2, close[0] - (i + 2))
          if expr
            v = eval_source(inner, node)
            emit_value(v)
          else
            exec_source(inner, node)
          end
          i = close[1]
          start = i
          next
        end
        i += 1
      end
      write(text.byte_slice(start, limit - start), SpanKind::MacroDef, @macro_file, range) if start < limit
    end

    private def clamp_byte(offset : Int32, limit : Int32) : Int32
      return 0 if offset < 0
      return limit if offset > limit
      offset
    end

    private def emit_splice(c : Syntax::Node) : Nil
      case c.kind
      when .interpolation?
        children = c.named_children
        if children.size == 1 && children[0].kind.macro_expression?
          # `#{ {{e}} }` splices the value of `e` (string-interpolated).
          inner = children[0].named_child(0) || fail!("can't execute MacroExpression in a macro", children[0])
          v = eval(inner)
          if v.is_a?(StrV)
            write(v.value, SpanKind::CallSite, @call_file, @call.range)
          else
            write(format_value(v, @max_output.to_i64 - @io.size), SpanKind::CallSite, @call_file, @call.range)
          end
        else
          write("\#{", SpanKind::MacroDef, @macro_file, c.range)
          children.each do |ch|
            if ch.kind.interpolation? || MACRO_NODES.includes?(ch.kind)
              emit_splice(ch)
            else
              emit_spliced(ch)
            end
          end
          write("}", SpanKind::MacroDef, @macro_file, c.range)
        end
      when .macro_expression?
        emit_expression(c)
      when .macro_statement?
        c.named_children.each { |s| exec_stmt(s) }
      when .macro_if?, .macro_unless?
        emit_if(c)
      when .macro_for?
        emit_for(c)
      when .macro_begin?
        (c.field(Syntax::Field::Body) || c).tap { |b| write_body(b) if b != c }
      when .macro_verbatim?
        if inner = c.field(Syntax::Field::Body)
          write(inner.text, SpanKind::MacroDef, @macro_file, inner.range)
        end
      when .macro_var?
        write(fresh_name(c), SpanKind::CallSite, @call_file, @call.range)
      else
        write(c.text, SpanKind::MacroDef, @macro_file, c.range)
      end
    end

    # Finds matching `}}`/`%}` tracking `{}` nesting while skipping string,
    # char, percent, and regex literals as well as `# ...` line comments.
    # Operates on UTF-8 bytes; returns {inner_end_byte, after_byte}.
    private def find_tag_close(bytes : Bytes, from : Int32, expr : Bool) : {Int32, Int32}?
      depth = 0
      i = from
      size = bytes.size
      prev_non_ws : UInt8? = nil
      while i < size
        b = bytes[i]
        if b == '"'.ord
          i = skip_double_quoted(bytes, i + 1)
          prev_non_ws = '"'.ord.to_u8
          next
        elsif b == '\''.ord
          i = skip_single_quoted(bytes, i + 1)
          prev_non_ws = '\''.ord.to_u8
          next
        elsif b == '#'.ord
          i = skip_line_comment(bytes, i + 1)
          prev_non_ws = '\n'.ord.to_u8
          next
        elsif b == '%'.ord
          if !expr && depth == 0 && i + 1 < size && bytes[i + 1] == '}'.ord
            return {i, i + 2}
          end
          if next_i = skip_percent_literal(bytes, i)
            i = next_i
            prev_non_ws = '"'.ord.to_u8
            next
          end
        elsif b == '/'.ord && regex_start?(bytes, i, prev_non_ws)
          i = skip_regex_literal(bytes, i + 1)
          prev_non_ws = '/'.ord.to_u8
          next
        elsif b == '{'.ord
          depth += 1
        elsif b == '}'.ord
          if depth == 0
            if expr && i + 1 < size && bytes[i + 1] == '}'.ord
              return {i, i + 2}
            end
          else
            depth -= 1
          end
        end
        prev_non_ws = b unless b == ' '.ord || b == '\t'.ord || b == '\r'.ord
        i += 1
      end
      nil
    end

    private def skip_double_quoted(bytes : Bytes, from : Int32) : Int32
      i = from
      size = bytes.size
      while i < size
        b = bytes[i]
        if b == '\\'.ord
          i += 2
          next
        elsif b == '#'.ord && i + 1 < size && bytes[i + 1] == '{'.ord
          i = skip_interpolation(bytes, i + 2)
          next
        elsif b == '"'.ord
          return i + 1
        end
        i += 1
      end
      size
    end

    private def skip_single_quoted(bytes : Bytes, from : Int32) : Int32
      i = from
      size = bytes.size
      while i < size
        b = bytes[i]
        if b == '\\'.ord
          i += 2
          next
        elsif b == '\''.ord
          return i + 1
        end
        i += 1
      end
      size
    end

    private def skip_line_comment(bytes : Bytes, from : Int32) : Int32
      i = from
      size = bytes.size
      while i < size
        return i + 1 if bytes[i] == '\n'.ord
        i += 1
      end
      size
    end

    private def skip_percent_literal(bytes : Bytes, from : Int32) : Int32?
      size = bytes.size
      return nil unless from + 1 < size
      b1 = bytes[from + 1]
      interpolate = true
      open_idx = from + 1
      if b1 == 'q'.ord || b1 == 'Q'.ord || b1 == 'r'.ord || b1 == 'w'.ord || b1 == 'i'.ord || b1 == 'x'.ord
        return nil unless from + 2 < size
        open_b = bytes[from + 2]
        return nil unless percent_delimiter?(open_b)
        interpolate = b1 == 'Q'.ord || b1 == 'r'.ord || b1 == 'x'.ord
        open_idx = from + 2
      elsif percent_delimiter?(b1)
        open_b = b1
      else
        return nil
      end

      close_b = case open_b
                when '('.ord then ')'.ord.to_u8
                when '['.ord then ']'.ord.to_u8
                when '<'.ord then '>'.ord.to_u8
                when '{'.ord then '}'.ord.to_u8
                else              '|'.ord.to_u8
                end

      nest = 1
      i = open_idx + 1
      while i < size
        b = bytes[i]
        if b == '\\'.ord
          i += 2
          next
        elsif interpolate && b == '#'.ord && i + 1 < size && bytes[i + 1] == '{'.ord
          i = skip_interpolation(bytes, i + 2)
          next
        elsif open_b != close_b && b == open_b
          nest += 1
        elsif b == close_b
          nest -= 1
          return i + 1 if nest == 0
        end
        i += 1
      end
      size
    end

    private def percent_delimiter?(b : UInt8) : Bool
      b == '('.ord || b == '['.ord || b == '<'.ord || b == '{'.ord || b == '|'.ord
    end

    private def regex_start?(bytes : Bytes, i : Int32, prev_non_ws : UInt8?) : Bool
      return false unless i + 1 < bytes.size
      nxt = bytes[i + 1]
      return false if nxt == '/'.ord || nxt == '='.ord
      return true if prev_non_ws.nil?
      case prev_non_ws
      when '('.ord, '['.ord, '{'.ord, ','.ord, ';'.ord, '='.ord, '~'.ord, '!'.ord,
           '?'.ord, ':'.ord, '&'.ord, '|'.ord, '+'.ord, '-'.ord, '*'.ord, '<'.ord,
           '>'.ord, '^'.ord, '%'.ord, '\n'.ord
        true
      else
        false
      end
    end

    private def skip_regex_literal(bytes : Bytes, from : Int32) : Int32
      i = from
      size = bytes.size
      while i < size
        b = bytes[i]
        if b == '\\'.ord
          i += 2
          next
        elsif b == '#'.ord && i + 1 < size && bytes[i + 1] == '{'.ord
          i = skip_interpolation(bytes, i + 2)
          next
        elsif b == '/'.ord
          return i + 1
        end
        i += 1
      end
      size
    end

    private def skip_interpolation(bytes : Bytes, from : Int32) : Int32
      depth = 1
      i = from
      size = bytes.size
      prev_non_ws : UInt8? = nil
      while i < size
        b = bytes[i]
        if b == '"'.ord
          i = skip_double_quoted(bytes, i + 1)
          prev_non_ws = '"'.ord.to_u8
          next
        elsif b == '\''.ord
          i = skip_single_quoted(bytes, i + 1)
          prev_non_ws = '\''.ord.to_u8
          next
        elsif b == '#'.ord
          i = skip_line_comment(bytes, i + 1)
          prev_non_ws = '\n'.ord.to_u8
          next
        elsif b == '%'.ord
          if next_i = skip_percent_literal(bytes, i)
            i = next_i
            prev_non_ws = '"'.ord.to_u8
            next
          end
        elsif b == '/'.ord && regex_start?(bytes, i, prev_non_ws)
          i = skip_regex_literal(bytes, i + 1)
          prev_non_ws = '/'.ord.to_u8
          next
        elsif b == '{'.ord
          depth += 1
        elsif b == '}'.ord
          depth -= 1
          return i + 1 if depth == 0
        end
        prev_non_ws = b unless b == ' '.ord || b == '\t'.ord || b == '\r'.ord
        i += 1
      end
      size
    end

    private def eval_source(src : String, node : Syntax::Node) : Value
      tree = @parser.parse(src)
      fail!("can't parse {{ #{src} }}", node) if tree.has_error?
      last : Value = NopV.new
      tree.root.named_children.each do |c|
        next if c.kind.comment?
        last = eval(c)
      end
      last
    end

    private def exec_source(src : String, node : Syntax::Node) : Nil
      tree = @parser.parse(src)
      fail!("can't parse {% #{src} %}", node) if tree.has_error?
      tree.root.named_children.each { |c| exec_stmt(c) }
    end

    private def emit_value(v : Value) : Nil
      if v.is_a?(NodeV) && from_caller?(v.node)
        text = format_value(v, @max_output.to_i64 - @io.size)
        if text.bytesize == v.node.range.size
          is_block = @call_block_range.try(&.covers?(v.node.range)) || false
          write(text, SpanKind::Exact, @call_file, v.node.range, from_yield: is_block)
        else
          write(text, SpanKind::CallSite, @call_file, @call.range)
        end
      elsif v.is_a?(MacroIdV) && (sr = v.source_range) && v.text.bytesize == sr.size
        write(v.text, SpanKind::Exact, @call_file, sr, from_yield: false)
      else
        remaining = @max_output.to_i64 - @io.size
        remaining = 0_i64 if remaining < 0
        write(format_value(v, remaining), SpanKind::CallSite, @call_file, @call.range)
      end
    end

    private def emit_expression(node : Syntax::Node) : Nil
      node.named_children.each do |inner|
        next if inner.kind.comment?
        if inner.kind.yield?
          emit_yield(inner)
        else
          v = eval(inner)
          emit_value(v)
        end
      end
    end

    private def yield_arg_nodes(node : Syntax::Node) : Array(Syntax::Node)
      out = [] of Syntax::Node
      node.named_children.each do |c|
        next if c.kind.comment?
        if c.kind.argument_list?
          c.named_children.each { |a| out << a unless a.kind.comment? }
        else
          out << c
        end
      end
      out
    end

    private def emit_yield(node : Syntax::Node) : Nil
      block = @call_block || return
      body = block.body || return
      arg_nodes = yield_arg_nodes(node)

      block_vars = {} of String => Value
      arg_nodes.each_with_index do |arg_node, i|
        val = eval(arg_node)
        if param = block.params[i]?
          block_vars[param] = val
        end
      end

      yr = block.yield_range || body.range
      slice = yr == body.range ? body.text : body.tree.text.byte_slice(yr.start, yr.size)

      if block_vars.empty?
        write("begin\n", SpanKind::MacroDef, @macro_file, node.range)
        write(slice, SpanKind::Exact, @call_file, yr, from_yield: true)
        write(" end", SpanKind::MacroDef, @macro_file, node.range)
        return
      end

      # Mirror Crystal's ReplaceBlockVarsTransformer: replace `{{ var }}`
      # macro expressions whose inner node is a bound block parameter.
      replacements = [] of {Int32, Int32, Value}
      base = yr.start.to_i
      limit = slice.bytesize
      body.walk do |c|
        if c.kind.macro_expression?
          inners = c.named_children.reject(&.kind.comment?)
          if inners.size == 1 && inners[0].kind.identifier?
            if val = block_vars[inners[0].text]?
              s = clamp_byte(c.start_byte.to_i - base, limit)
              e = clamp_byte(c.end_byte.to_i - base, limit)
              replacements << {s, e, val}
              next false
            end
          end
        end
        true
      end

      write("begin\n", SpanKind::MacroDef, @macro_file, node.range)
      if replacements.empty?
        write(slice, SpanKind::Exact, @call_file, yr, from_yield: true)
      else
        pos = 0
        replacements.each do |(s, e, val)|
          next if s < pos
          if s > pos
            sub_r = TextRange.new((yr.start + pos).to_u32, (yr.start + s).to_u32)
            write(slice.byte_slice(pos, s - pos), SpanKind::Exact, @call_file, sub_r, from_yield: true)
          end
          emit_value(val)
          pos = e
        end
        if pos < limit
          sub_r = TextRange.new((yr.start + pos).to_u32, yr.end)
          write(slice.byte_slice(pos, limit - pos), SpanKind::Exact, @call_file, sub_r, from_yield: true)
        end
      end
      write(" end", SpanKind::MacroDef, @macro_file, node.range)
    end

    private def emit_if(node : Syntax::Node) : Nil
      cond = node.field(Syntax::Field::Cond)
      cond_val = cond ? eval(cond) : NilV.new
      take_then = node.kind.macro_unless? ? !cond_val.truthy? : cond_val.truthy?
      if take_then
        then_body = node.field(Syntax::Field::Then)
        then_body.try { |b| write_body(b) }
      else
        else_node = node.field(Syntax::Field::Else)
        return unless else_node
        case else_node.kind
        when .macro_else?
          body = else_node.field(Syntax::Field::Body) || else_node.named_children.first?
          body.try { |b| write_body(b) }
        when .macro_elsif?
          emit_if(else_node)
        else
          write_body(else_node)
        end
      end
    end

    private def emit_for(node : Syntax::Node) : Nil
      var_nodes = node.fields(Syntax::Field::Var)
      iterable_node = node.field(Syntax::Field::Cond)
      fail!("malformed for loop in macro", node) unless iterable_node
      iterable = eval(iterable_node)
      body = node.field(Syntax::Field::Body)

      names = var_nodes.map(&.text)
      index = 0
      each_entry(iterable, node) do |entry|
        step!(node)
        entry.each_with_index do |v, i|
          @vars[names[i]] = v if i < names.size
        end
        body.try { |b| write_body(b) }
        index += 1
      end
      names.each { |n| @vars.delete(n) }
    end

    private def each_entry(v : Value, node : Syntax::Node, & : Array(Value) -> Nil) : Nil
      case v
      when ArrV, TupV
        v.elems.each_with_index { |e, i| yield [e, NumV.new(i.to_i64)] }
      when HashV
        v.entries.each_with_index { |e, i| yield [e.key, e.value, NumV.new(i.to_i64)] }
      when NTupV
        v.entries.each_with_index { |e, i| yield [MacroIdV.new(e.name), e.value, NumV.new(i.to_i64)] }
      when RangeV
        elems = v.to_a || fail!("can't iterate #{v.class_desc} in macro for", node)
        elems.each_with_index { |e, i| yield [e, NumV.new(i.to_i64)] }
      else
        fail!("can't iterate #{v.class_desc} in macro for", node)
      end
    end

    private def fresh_name(node : Syntax::Node) : String
      children = node.named_children
      name = children.first?.try(&.text) || node.text
      buf = BoundedOutput.new(@max_output.to_i64, @max_output)
      buf << name
      (children[1..]? || [] of Syntax::Node).each do |k|
        buf << ':'
        eval(k).macro_to_s(buf)
      end
      key = buf.to_s
      @fresh[key] ||= begin
        n = "__temp_#{@temp_counter}"
        @temp_counter += 1
        n
      end
    end

    # ------------------------------------------------------------------
    # Statement / expression evaluation (code inside {{ }} and {% %})
    # ------------------------------------------------------------------

    private def exec_stmt(node : Syntax::Node) : Nil
      return if node.kind.comment?
      case node.kind
      when .expressions?
        node.named_children.each { |c| exec_stmt(c) }
      else
        eval(node)
      end
    end

    def eval(node : Syntax::Node) : Value
      step!(node)
      case node.kind
      when .integer?
        NumV.new(Converter.parse_int(node.text), node.text)
      when .float_node?
        NumV.new(Converter.parse_float(node.text), node.text)
      when .string_node?
        eval_string(node)
      when .chained_string?
        StrV.new(node.named_children.map { |c| eval(c).as(StrV).value }.join)
      when .symbol_node?
        SymV.new(Converter.symbol_value(node))
      when .char_node?
        CharV.new(Converter.char_value(node.text))
      when .true_node?
        BoolV.new(true)
      when .false_node?
        BoolV.new(false)
      when .nil_node?
        NilV.new
      when .regex_node?
        RegexV.new(Converter.normalize_regex_text(node.text))
      when .array_node?
        eval_collection(node)
      when .tuple_node?
        TupV.new(node.named_children.reject(&.kind.comment?).map { |c| eval(c) })
      when .hash_node?
        entries = [] of PairV
        of_key = node.field(Syntax::Field::OfKey)
        of_value = node.field(Syntax::Field::OfValue)
        node.named_children.each do |entry|
          next if entry == of_key || entry == of_value || entry.kind.comment?
          if entry.kind.hash_entry?
            entries << PairV.new(eval(entry.named_child(0).not_nil!), eval(entry.named_child(1).not_nil!))
          else
            entries << PairV.new(eval(entry), NilV.new.as(Value))
          end
        end
        of = of_key && of_value ? PairV.new(convert(of_key), convert(of_value)) : nil
        HashV.new(entries, of)
      when .named_tuple?
        ntup = [] of NamedV
        node.named_children.each do |entry|
          next unless entry.kind.named_expr?
          ntup << NamedV.new(Converter.named_key(entry), eval(Converter.named_value(entry)))
        end
        NTupV.new(ntup)
      when .range_node?
        from = node.field(Syntax::Field::Begin)
        to = node.field(Syntax::Field::End)
        f : Value = from ? eval(from) : NopV.new
        t : Value = to ? eval(to) : NopV.new
        RangeV.new(f, t, node.text.includes?("..."))
      when .identifier?
        name = node.text
        @vars[name]? || eval_top_level(name, [] of Value, node)
      when .instance_var?
        eval_instance_var(node)
      when .global_var?, .class_var?
        convert(node)
      when .self_node?
        NodeV.new(node, "Self")
      when .pseudo_constant?
        convert(node)
      when .constant?, .generic_instance_type?, .union_type?, .nilable_type?, .nilable_constant?, .proc_type?, .generic_type?, .pointer_type?, .static_array_type?, .tuple_type?, .named_tuple_type?, .class_type?, .splat_type?, .double_splat_type?
        if VERSION_PATHS.includes?(node.text)
          @host.crystal_version.try { |v| StrV.new(v) } ||
            fail!("can't resolve path #{node.text} in macro", node)
        else
          resolve_path(node)
        end
      when .heredoc_start?
        eval_heredoc(node)
      when .heredoc_body?
        eval_heredoc_body(nil, node)
      when .call?, .implicit_object_call?
        eval_call(node)
      when .index_call?
        eval_index_call(node)
      when .assign?
        eval_assign(node)
      when .op_assign?
        eval_op_assign(node)
      when .and?
        parts = node.named_children.reject(&.kind.operator?)
        l = eval(parts[0])
        l.truthy? ? eval(parts[1]) : l
      when .or?
        parts = node.named_children.reject(&.kind.operator?)
        l = eval(parts[0])
        l.truthy? ? l : eval(parts[1])
      when .not?
        operand = node.named_children.reject(&.kind.operator?).first? || node.field(Syntax::Field::Rhs)
        BoolV.new(!(operand ? eval(operand) : NilV.new).truthy?)
      when .if?, .unless?, .conditional?, .modifier_if?, .modifier_unless?, .elsif?
        eval_if(node)
      when .yield?
        eval_yield(node)
      when .begin?
        last : Value = NopV.new
        node.named_children.each do |c|
          next if c.kind.comment?
          last = eval(c)
        end
        last
      when .expressions?, .then?, .else?, .in?, .when?
        last = NopV.new.as(Value)
        node.named_children.each do |c|
          next if c.kind.comment?
          last = eval(c)
        end
        last
      when .underscore?
        NodeV.new(node, "Underscore")
      when .splat?, .double_splat?
        operand = node.named_children.first?
        interpret(operand ? eval(operand) : NilV.new, node.kind.splat? ? "splat" : "double_splat", [] of Value, nil, nil, node)
      else
        desc = convert(node).class_desc
        fail!("can't execute #{desc} in a macro", node)
      end
    end

    private def eval_string(node : Syntax::Node) : Value
      children = node.named_children
      if children.empty? || !children.any?(&.kind.interpolation?)
        return StrV.new(Converter.string_value(node))
      end
      # StringInterpolation: concatenate literal_content (cooked) and
      # interpolation pieces (eval then to_s — the compiler's quirk of
      # printing StringLiteral quoted is kept).
      eval_string_pieces(children)
    end

    private def eval_string_pieces(children : Array(Syntax::Node)) : Value
      buf = BoundedOutput.new(@max_output.to_i64, @max_output)
      children.each do |c|
        case c.kind
        when .literal_content?, .escape_sequence?
          buf << Converter.unescape(c.text)
        when .interpolation?
          inner = c.named_children.first?
          if inner && inner.kind.string_node? && !inner.named_children.any?(&.kind.interpolation?)
            # Crystal's `MacroInterpreter#visit(StringInterpolation)` emits direct
            # StringLiteral interpolation entries unquoted (`exp.value`), while
            # evaluated expressions returning a StringLiteral use `to_s`.
            buf << Converter.string_value(inner)
          else
            (inner ? eval(inner) : NilV.new).macro_to_s(buf)
          end
        when .heredoc_end?
          # skip delimiter
        else
          buf << c.text
        end
      end
      StrV.new(buf.to_s)
    end

    private def eval_heredoc(node : Syntax::Node) : Value
      body = Syntax.heredoc_body_for(node) || fail!("unterminated heredoc", node)
      eval_heredoc_body(node, body)
    end

    private def eval_heredoc_body(start_node : Syntax::Node?, body : Syntax::Node) : Value
      pieces = Converter.heredoc_pieces(start_node, body) || fail!("unterminated heredoc", start_node || body)
      buf = BoundedOutput.new(@max_output.to_i64, @max_output)
      pieces.each do |p|
        case p
        when String
          buf << p
        else
          inner = p.named_children.first?
          (inner ? eval(inner) : NilV.new).macro_to_s(buf)
        end
      end
      StrV.new(buf.to_s)
    end

    private def eval_collection(node : Syntax::Node) : Value
      elems = [] of Value
      of_node = node.field(Syntax::Field::Of)
      node.named_children.each do |c|
        next if c == of_node || c.kind.comment?
        if c.kind.splat?
          inner = c.named_children.first?
          v = inner ? eval(inner) : NilV.new
          case v
          when ArrV, TupV then elems.concat(v.elems)
          else                 elems << interpret(v, "splat", [] of Value, nil, nil, c)
          end
        else
          elems << eval(c)
        end
      end
      # The `of` type is syntax: convert it, don't eval or resolve it.
      of_val : Value? = if of_node
        convert(of_node)
      elsif node.text.starts_with?("%i")
        PathV.new(["Symbol"], global: true)
      elsif node.text.starts_with?("%w")
        PathV.new(["String"], global: true)
      end
      ArrV.new(elems, of_val)
    end

    private def eval_instance_var(node : Syntax::Node) : Value
      case node.text
      when "@type"
        @host.at_type || fail!("can't use @type here (no type context)", node)
      when "@caller"
        ArrV.new([NodeV.new(@call, "Call").as(Value)])
      when "@top_level"
        @host.at_top_level || fail!("can't use @top_level here (no top-level context)", node)
      when "@def"
        fail!("can't use @def in this expansion", node)
      else
        NodeV.new(node, "InstanceVar")
      end
    end

    private def resolve_path(node : Syntax::Node) : Value
      resolve_host(@host.resolve_path(node.text)) ||
        fail!("can't resolve path #{node.text} in macro", node)
    end

    # nil-able variant for `resolve?`.
    def resolve_path?(node : Syntax::Node) : Value?
      resolve_host(@host.resolve_path(node.text))
    end

    def resolve_path_text?(text : String) : Value?
      resolve_host(@host.resolve_path(text))
    end

    private def resolve_host(result : TypeRef | Value | Syntax::Node | Nil) : Value?
      case result
      when TypeRef      then TypeNodeV.new(result)
      when Value        then result
      when Syntax::Node then convert(result)
      end
    end

    private def eval_if(node : Syntax::Node) : Value
      cond = node.field(Syntax::Field::Cond)
      cond_val = cond ? eval(cond) : NilV.new
      positive = node.kind.if? || node.kind.conditional? || node.kind.modifier_if? || node.kind.elsif?
      take_then = positive ? cond_val.truthy? : !cond_val.truthy?
      branch = node.field(take_then ? Syntax::Field::Then : Syntax::Field::Else)
      return NopV.new unless branch
      last : Value = NopV.new
      if branch.kind.expressions? || branch.kind.else? || branch.kind.elsif?
        if branch.kind.elsif?
          return eval(branch)
        end
        branch.named_children.each do |c|
          next if c.kind.comment?
          last = eval(c)
        end
      else
        last = eval(branch)
      end
      last
    end

    private def eval_yield(node : Syntax::Node) : Value
      if block = @call_block
        if body = block.body
          arg_nodes = yield_arg_nodes(node)
          saved = [] of {String, Value?}
          arg_nodes.each_with_index do |arg_node, i|
            val = eval(arg_node)
            if param = block.params[i]?
              saved << {param, @vars[param]?}
              @vars[param] = val
            end
          end
          begin
            last : Value = NopV.new
            eval_children(body) { |c| last = eval(c) }
            return last
          ensure
            saved.reverse_each do |(k, prev)|
              prev ? (@vars[k] = prev) : @vars.delete(k)
            end
          end
        end
      end
      NopV.new
    end

    private def eval_children(node : Syntax::Node, & : Syntax::Node ->) : Nil
      if node.kind.expressions?
        node.named_children.each { |c| yield c unless c.kind.comment? }
      else
        yield node unless node.kind.comment?
      end
    end

    private def eval_for_receiver(node : Syntax::Node) : Value
      # Var shortcut like the compiler: a macro var is used directly.
      eval(node)
    end

    private def eval_assign(node : Syntax::Node) : Value
      lhs = node.field(Syntax::Field::Lhs)
      rhs_node = node.field(Syntax::Field::Rhs)
      fail!("malformed assign in macro", node) unless lhs && rhs_node
      value = eval(rhs_node)
      assign_to(lhs, value, node)
      value
    end

    private def assign_to(lhs : Syntax::Node, value : Value, node : Syntax::Node) : Nil
      case lhs.kind
      when .identifier?, .underscore?
        @vars[lhs.text] = value
      when .index_call?
        recv_node, recv = index_call_receiver(lhs)
        args = index_call_args(lhs, recv_node).map { |a| eval(a) }
        interpret(recv, "[]=", args + [value], nil, nil, node)
      when .call?, .implicit_object_call?
        if lhs.kind.implicit_object_call? && lhs.field(Syntax::Field::Method).nil?
          if idx = lhs.named_children.find(&.kind.index_call?)
            recv_node, recv = index_call_receiver(idx, implicit: true, outer_receiver: lhs.field(Syntax::Field::Receiver))
            args = index_call_args(idx, recv_node).map { |a| eval(a) }
            interpret(recv, "[]=", args + [value], nil, nil, node)
            return
          end
        end
        recv_node = lhs.field(Syntax::Field::Receiver)
        recv = if recv_node
                 eval(recv_node)
               elsif lhs.kind.implicit_object_call?
                 @implicit_obj || fail!("implicit object call outside block", lhs)
               else
                 fail!("can't assign to #{lhs.text} in a macro", lhs)
               end
        raw_name = lhs.field_text(Syntax::Field::Method) || ""
        raw_name = raw_name.lchop('.').lstrip if lhs.kind.implicit_object_call?
        interpret(recv, raw_name + "=", [value], nil, nil, node)
      else
        fail!("can't assign to #{lhs.text} in a macro", lhs)
      end
    end

    private def eval_op_assign(node : Syntax::Node) : Value
      lhs = node.field(Syntax::Field::Lhs).not_nil!
      rhs_node = node.field(Syntax::Field::Rhs).not_nil!
      current = eval(lhs)
      rhs = eval(rhs_node)
      op_text = node.text[/[+\-*\/%|&^]+(?==)/]? || "+"
      value = interpret(current, op_text, [rhs], nil, nil, node)
      assign_to(lhs, value, node)
      value
    end

    private def index_call_op(node : Syntax::Node) : String
      close = node.children.reverse_each.find { |c| !c.named? && c.type.starts_with?(']') }
      "[]#{close.try(&.type.lchop(']'))}"
    end

    private def index_call_receiver(node : Syntax::Node, *, implicit : Bool = false, outer_receiver : Syntax::Node? = nil) : {Syntax::Node?, Value}
      recv_node = node.field(Syntax::Field::Receiver) || outer_receiver
      if recv_node.nil? && !implicit
        first = node.named_child(0)
        recv_node = first if first && !first.kind.operator? && !first.kind.argument_list?
      end
      recv = if recv_node
               eval_for_receiver(recv_node)
             elsif implicit
               @implicit_obj || fail!("implicit object call outside block", node)
             else
               fail!("malformed index call", node)
             end
      {recv_node, recv}
    end

    private def eval_index_call(node : Syntax::Node, *, implicit : Bool = false, outer_receiver : Syntax::Node? = nil) : Value
      recv_node, recv = index_call_receiver(node, implicit: implicit, outer_receiver: outer_receiver)
      args = index_call_args(node, recv_node).map { |a| eval(a) }
      interpret(recv, index_call_op(node), args, nil, nil, node)
    end

    # Argument nodes of an `index_call` (`recv[a, k: v]`): receiver skipped,
    # the `operator` token skipped, `argument_list` flattened.
    private def index_call_args(node : Syntax::Node, recv_node : Syntax::Node? = nil) : Array(Syntax::Node)
      skip = recv_node || node.field(Syntax::Field::Receiver)
      if skip.nil?
        first = node.named_child(0)
        skip = first if first && !first.kind.operator? && !first.kind.argument_list?
      end
      args = [] of Syntax::Node
      node.named_children.each do |ch|
        next if ch == skip || ch.kind.operator? || ch.kind.comment?
        if ch.kind.argument_list?
          ch.named_children.each { |c| args << c unless c.kind.comment? }
        else
          args << ch
        end
      end
      args
    end

    private def eval_call(node : Syntax::Node) : Value
      receiver_node = node.field(Syntax::Field::Receiver)
      method_node = node.field(Syntax::Field::Method)
      if node.kind.implicit_object_call? && method_node.nil?
        if idx = node.named_children.find(&.kind.index_call?)
          return eval_index_call(idx, implicit: true, outer_receiver: receiver_node)
        end
      end
      name = method_node.try(&.text) || (receiver_node ? "call" : node.named_child(0).try(&.text) || "")
      name = name.lchop('.').lstrip if node.kind.implicit_object_call?
      implicit_recv = node.kind.implicit_object_call? && receiver_node.nil?

      args_node = node.field(Syntax::Field::Arguments)
      positional_nodes = [] of Syntax::Node
      named_nodes = [] of {String, Syntax::Node}
      (args_node.try(&.named_children) || [] of Syntax::Node).each do |c|
        next if c.kind.block_argument? || c.kind.comment?
        c.kind.named_expr? ? named_nodes << {Converter.named_key(c), Converter.named_value(c)} : positional_nodes << c
      end

      # `x.is_a?(T)` / `x.responds_to?(T)`: the type arg is a macro class
      # name resolved here, not through the host.
      if (receiver_node || implicit_recv) && name == "is_a?" && positional_nodes.size == 1
        recv = receiver_node ? eval(receiver_node) : (@implicit_obj || fail!("implicit object call outside block", node))
        return BoolV.new(macro_type_check(recv, positional_nodes[0]))
      end

      block_node = node.field(Syntax::Field::Block)
      block = block_node ? make_block(block_node) : nil
      if block.nil?
        # `&.expr` shorthand
        ba = node.named_children.find(&.kind.block_argument?) ||
             args_node.try(&.named_children).try(&.find(&.kind.block_argument?))
        if ba
          inner = ba.named_children.find { |c| !c.kind.comment? }
          short_assign = inner && (inner.kind.assign? || inner.kind.op_assign?) &&
                         inner.field(Syntax::Field::Lhs).try(&.kind.implicit_object_call?)
          if inner && (inner.kind.implicit_object_call? || short_assign)
            block = CallBlock.new([] of String, nil, nil, implicit_node: inner)
          else
            fail!("unsupported block argument #{ba.text} in a macro", ba)
          end
        end
      end

      if receiver_node
        recv = eval_for_receiver(receiver_node)
        args = positional_nodes.map { |a| eval(a) }
        named_args = named_nodes.map { |e| NamedV.new(e[0], eval(e[1])) }
        interpret(recv, name, args, named_args, block, node)
      elsif implicit_recv
        recv = @implicit_obj || fail!("implicit object call outside block", node)
        args = positional_nodes.map { |a| eval(a) }
        named_args = named_nodes.map { |e| NamedV.new(e[0], eval(e[1])) }
        interpret(recv, name, args, named_args, block, node)
      else
        args = positional_nodes.map { |a| eval(a) }
        named_args = named_nodes.map { |e| NamedV.new(e[0], eval(e[1])) }
        eval_top_level(name, args, node, named_args, block)
      end
    end

    private def macro_type_check(recv : Value, arg : Syntax::Node) : Bool
      # `x.is_a?(A | B)` — union of macro types
      if arg.kind.union_type?
        return arg.named_children.any? { |c| macro_type_check(recv, c) }
      end
      if arg.kind.call? && arg.field_text(Syntax::Field::Method) == "|"
        lhs = arg.field(Syntax::Field::Receiver)
        rhs = arg.field(Syntax::Field::Arguments).try(&.named_children.first?)
        return (lhs ? macro_type_check(recv, lhs) : false) || (rhs ? macro_type_check(recv, rhs) : false)
      end
      name = arg.kind.constant? ? arg.text : (convert(arg).is_a?(NodeV) ? arg.text : nil)
      return false unless name
      unless KNOWN_TYPES.includes?(name)
        fail!("undefined macro type '#{name}'", arg)
      end
      recv.is_a_type?(name)
    end

    # Top-level macro methods intentionally kept fail-closed (external I/O,
    # subprocesses, host-target flags, compiler-only type parsing, or debug
    # inspection). Tracked by `tools/macro_parity/api_matrix.py`.
    UNSUPPORTED_TOP_LEVEL = Set{
      "`",
      "debug",
      "env",
      "file_exists?",
      "host_flag?",
      "p!",
      "pp!",
      "read_dir",
      "read_file",
      "read_file?",
      "run",
      "system",
    }

    # Methods callable without a receiver inside macro code (compiler's
    # top-level macro methods).
    private def eval_top_level(name : String, args : Array(Value), node : Syntax::Node, named_args = nil, block = nil) : Value
      case name
      when "raise"
        fail!(macro_raise_message(args), node)
      when "flag?"
        flag_name = args.first?.try { |a| a.is_a?(SymV) ? check_string_size(a.name) : format_value(a) } || ""
        if (v = @host.flag?(flag_name)).nil?
          fail!("flag? is not supported here", node)
        else
          BoolV.new(v)
        end
      when "puts"
        if out_io = @stdout_io
          args.each do |arg|
            out_io.puts(arg.is_a?(StrV) ? arg.value : format_value(arg))
          end
        end
        NopV.new
      when "print"
        if out_io = @stdout_io
          args.each do |arg|
            out_io.print(arg.is_a?(StrV) ? arg.value : format_value(arg))
          end
        end
        NopV.new
      when "p", "pp"
        if out_io = @stdout_io
          args.each do |arg|
            out_io.puts(format_value(arg))
          end
        end
        NopV.new
      when "debug!"
        NopV.new
      when "warning"
        # Crystal emits a compiler warning and produces no code.
        NopV.new
      when "skip_file"
        raise SkipFile.new
      when "compare_versions"
        a = args[0]?.try { |v| string_arg(v) }
        b = args[1]?.try { |v| string_arg(v) }
        fail!("compare_versions expects string literals", node) unless a && b
        NumV.new(compare_versions(a, b, node).to_i64)
      when "parse_type"
        fail!("wrong number of arguments for 'parse_type' (given #{args.size}, expected 1)", node) unless args.size == 1
        arg = args[0]
        fail!("argument to parse_type must be a StringLiteral, not #{arg.class_desc}", node) unless arg.is_a?(StrV)
        type_str = arg.value
        fail!("argument to parse_type cannot be an empty value", node) if type_str.blank?
        parsed = Syntax::Parser.new.parse("__x : #{type_str}")
        if parsed.root.has_error?
          fail!("invalid type in parse_type: #{type_str}", node)
        end
        decl = parsed.root.named_children.find(&.kind.type_declaration?)
        type_node = decl.try(&.field(Syntax::Field::Type))
        fail!("invalid type in parse_type: #{type_str}", node) unless type_node
        convert(type_node)
      else
        if UNSUPPORTED_TOP_LEVEL.includes?(name)
          fail!("unsupported top-level macro method #{name}", node)
        end
        fail!("undefined macro variable or method '#{name}'", node)
      end
    end

    private def macro_raise_message(args : Array(Value)) : String
      return "macro raise" if args.empty?
      buf = BoundedOutput.new(@max_output.to_i64, @max_output)
      args.each_with_index do |arg, i|
        buf << ' ' if i > 0
        case arg
        when StrV     then buf << arg.value
        when SymV     then buf << arg.name
        when MacroIdV then buf << arg.text
        when CharV    then buf << arg.value
        else               arg.macro_to_s(buf)
        end
      end
      msg = buf.to_s
      msg.empty? ? "macro raise" : msg
    end

    private def string_arg(v : Value) : String?
      case v
      when StrV     then v.value
      when SymV     then v.name
      when MacroIdV then v.text
      else               nil
      end
    end

    private def compare_versions(a : String, b : String, node : Syntax::Node?) : Int32
      va = SemanticVersion.parse(a)
      vb = SemanticVersion.parse(b)
      va <=> vb
    rescue ex : Exception
      fail!("invalid version in compare_versions: #{ex.message}", node)
    end
  end
end
