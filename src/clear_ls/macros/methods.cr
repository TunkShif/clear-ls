module ClearLS::Macros
  class Interpreter
    # Methods intentionally kept fail-closed on AST/value receivers (e.g.,
    # non-deterministic RNG). Tracked by `tools/macros/parity/api_matrix.py`.
    UNSUPPORTED_METHODS = {
      "ArrayLiteral" => Set{"shuffle"},
      "TupleLiteral" => Set{"shuffle"},
    }

    # Method dispatch on a macro-time value (`recv.name(args)`), ported
    # from crystal/macros/methods.cr. Anything not listed fails closed.
    def interpret(recv : Value, name : String, args : Array(Value), named_args : Array(NamedV)? = nil, block : CallBlock? = nil, node : Syntax::Node? = nil) : Value
      step!(node)
      named = named_args || [] of NamedV

      # Universal methods
      case name
      when "id"
        no_args!(name, args, node)
        return interpret_id(recv)
      when "stringify"
        no_args!(name, args, node)
        return StrV.new(format_value(recv))
      when "symbolize"
        no_args!(name, args, node)
        return SymV.new(format_value(recv))
      when "class_name"
        no_args!(name, args, node)
        return StrV.new(recv.class_desc)
      when "==", "!="
        # Crystal's `MacroId#==`, `StringLiteral#==`, and `SymbolLiteral#==`
        # compare MacroId symmetrically against StringLiteral and SymbolLiteral
        # by text (while structural `ASTNode#==` in `includes?`/`Hash#[]` does not).
        a = args.first?
        eq = if args.size == 1 && a
               case {recv, a}
               when {MacroIdV, StrV} then recv.text == a.value
               when {StrV, MacroIdV} then recv.value == a.text
               when {MacroIdV, SymV} then recv.text == a.name
               when {SymV, MacroIdV} then recv.name == a.text
               else                       Macros.value_equals?(recv, a)
               end
             else
               false
             end
        return BoolV.new(name == "==" ? eq : !eq)
      when "nil?"
        no_args!(name, args, node)
        return BoolV.new(recv.is_a?(NilV) || recv.is_a?(NopV))
      when "!"
        no_args!(name, args, node)
        return BoolV.new(!recv.truthy?)
      when "doc"
        no_args!(name, args, node)
        return StrV.new(recv.is_a?(NodeV) ? node_doc(recv.node) : "")
      when "filename", "line_number", "column_number"
        no_args!(name, args, node)
        return NilV.new
      when "resolve", "resolve?"
        return resolve_value(recv, optional: name == "resolve?", node: node)
      when "raise"
        msg = macro_raise_message(args)
        if recv.is_a?(NodeV) && from_caller?(recv.node)
          fail!(msg, recv.node, in_caller: true)
        else
          fail!(msg, node)
        end
      when "warning"
        return NilV.new
      end

      case recv
      when NumV
        return interpret_number(recv, name, args, node)
      when StrV, SymV, MacroIdV
        return interpret_string(recv, name, args, named, block, node)
      when CharV
        return interpret_char(recv, name, args, node)
      when ArrV, TupV
        return interpret_array(recv, name, args, block, node)
      when HashV
        return interpret_hash(recv, name, args, block, node)
      when NTupV
        return interpret_ntuple(recv, name, args, block, node)
      when RangeV
        return interpret_range(recv, name, args, block, node)
      when BoolV, NilV
        # only universal methods
      when RegexV
        if name == "=~" || name == "==="
          re = to_regex(recv, node)
          return case (a = args.first?)
          when StrV     then BoolV.new(!!(re =~ a.value))
          when MacroIdV then BoolV.new(!!(re =~ a.text))
          else               BoolV.new(false)
          end
        end
      when NodeV
        return interpret_node(recv, name, args, block, node)
      when PathV
        return interpret_path(recv, name, args, node)
      when StringInterpV
        if name == "pieces" || name == "expressions"
          no_args!(name, args, node)
          return ArrV.new(recv.pieces.map { |p| p.is_a?(String) ? StrV.new(p).as(Value) : p })
        end
      when TypeNodeV
        if v = recv.ref.call(name, args, named, block, self)
          return v
        end
      end

      fail!("unsupported method #{recv.class_desc}##{name}", node)
    end

    # Positional and named members of an `annotation` node's
    # `arguments:` list.
    private def annotation_parts(n : Syntax::Node) : {Array(Syntax::Node), Array({String, Syntax::Node})}
      pos = [] of Syntax::Node
      named_ann = [] of {String, Syntax::Node}
      list = n.field(Syntax::Field::Arguments)
      (list ? list.named_children : n.named_children[1..]).each do |c|
        if c.kind.named_expr?
          named_ann << {Converter.named_key(c), Converter.named_value(c)}
        else
          pos << c
        end
      end
      {pos, named_ann}
    end

    # `x.resolve`/`x.resolve?`: a TypeNode resolves to itself; a
    # Path/Generic/Union/... node resolves through the host (a constant
    # resolves to its value node, a type to a TypeNode). Failing to
    # resolve raises, or returns nil for `resolve?`.
    private def resolve_value(recv : Value, *, optional : Bool, node : Syntax::Node?) : Value
      case recv
      when TypeNodeV
        recv
      when PathV
        resolve_path_text?(recv.to_s) || (optional ? NilV.new : fail!("can't resolve #{recv}", node))
      when NodeV
        case recv.desc
        when "Path", "Generic", "Union", "Metaclass", "ProcNotation", "Self", "NilableCast"
          resolve_path?(recv.node) || (optional ? NilV.new : fail!("can't resolve #{recv.node.text}", node))
        else
          optional ? NilV.new : fail!("can't resolve #{recv.node.text} (#{recv.desc})", node)
        end
      else
        fail!("can't resolve #{recv.class_desc}", node)
      end
    end

    private def no_args!(name : String, args : Array(Value), node : Syntax::Node?) : Nil
      fail!("wrong number of arguments for '#{name}' (given #{args.size}, expected 0)", node) unless args.empty?
    end

    private def interpret_id(recv : Value) : Value
      text = recv.is_a?(CharV) ? check_string_size(recv.value.to_s) : string_text(recv)
      case recv
      when NodeV
        if from_caller?(recv.node) && recv.node.text == text
          return MacroIdV.new(text, recv.node.range)
        end
      when MacroIdV
        if (sr = recv.source_range) && recv.text == text
          return MacroIdV.new(text, sr)
        end
      end
      MacroIdV.new(text)
    end

    # ------------------------------------------------------------------
    # Numbers
    # ------------------------------------------------------------------

    private def interpret_number(recv : NumV, name : String, args : Array(Value), node : Syntax::Node?) : Value
      case name
      when "to_i", "to_int"
        return NumV.new(recv.num.to_i64)
      when "to_f"
        return NumV.new(recv.num.to_f64)
      when "abs"
        return NumV.new(recv.num.is_a?(Float64) ? recv.num.as(Float64).abs : recv.num.as(Int64).abs)
      when "zero?"
        no_args!(name, args, node)
        return BoolV.new(recv.num == 0)
      when "~"
        no_args!(name, args, node)
        fail!("undefined method '~' for float literal: #{recv.text}", node) unless recv.int?
        val = ~recv.num.as(Int64)
        return NumV.new(val, format_num_with_suffix(val, recv))
      when "chr"
        no_args!(name, args, node)
        fail!("undefined method 'chr' for float literal: #{recv.text}", node) unless recv.int?
        begin
          return CharV.new(recv.num.as(Int64).chr)
        rescue ex : ArgumentError
          fail!(ex.message || "invalid char code", node)
        end
      when "kind"
        no_args!(name, args, node)
        return SymV.new(number_kind(recv))
      when "to_number"
        no_args!(name, args, node)
        return MacroIdV.new(recv.num.to_s)
      when "+", "-"
        if args.empty?
          if name == "+"
            return NumV.new(recv.num, format_num_with_suffix(recv.num, recv))
          else
            val = recv.int? ? -recv.num.as(Int64) : -recv.num.as(Float64)
            return NumV.new(val, format_num_with_suffix(val, recv))
          end
        end
        other = args.first
        other_num = other.is_a?(NumV) ? other : fail!("can't apply #{name} to #{other.class_desc}", node)
        return num_binary(recv, other_num, name, node)
      when "*", "/", "//", "%", "**", "<=>", "<", "<=", ">", ">=", "&", "|", "^", "<<", ">>"
        other = args.first? || fail!("wrong number of arguments for '#{name}'", node)
        other_num = other.is_a?(NumV) ? other : fail!("can't apply #{name} to #{other.class_desc}", node)
        return num_binary(recv, other_num, name, node)
      end
      fail!("unsupported method NumberLiteral##{name}", node)
    end

    private def number_kind(v : NumV) : String
      if m = v.text.match(/_(i8|i16|i32|i64|i128|u8|u16|u32|u64|u128|f32|f64)\z/)
        m[1]
      else
        v.int? ? "i32" : "f64"
      end
    end

    private def format_num_with_suffix(val : Int64 | Float64, orig : NumV) : String
      if m = orig.text.match(/(_(?:i8|i16|i32|i64|i128|u8|u16|u32|u64|u128|f32|f64))\z/)
        "#{val}#{m[1]}"
      else
        val.to_s
      end
    end

    private def num_binary(a : NumV, b : NumV, op : String, node : Syntax::Node?) : Value
      if a.int? && b.int? && op != "/"
        ai, bi = a.num.as(Int64), b.num.as(Int64)
        case op
        when "+" then NumV.new(ai &+ bi)
        when "-" then NumV.new(ai &- bi)
        when "*" then NumV.new(ai &* bi)
        when "**"
          if bi >= 0
            NumV.new(ai ** bi)
          else
            NumV.new(ai.to_f64 ** bi.to_f64)
          end
        when "//"
          fail!("division by zero", node) if bi == 0
          NumV.new(ai // bi)
        when "%"   then NumV.new(bi == 0 ? 0_i64 : ai % bi)
        when "<=>" then NumV.new((ai <=> bi).to_i64)
        when "<"   then BoolV.new(ai < bi)
        when "<="  then BoolV.new(ai <= bi)
        when ">"   then BoolV.new(ai > bi)
        when ">="  then BoolV.new(ai >= bi)
        when "&"   then NumV.new(ai & bi)
        when "|"   then NumV.new(ai | bi)
        when "^"   then NumV.new(ai ^ bi)
        when "<<"  then NumV.new(ai << bi)
        when ">>"  then NumV.new(ai >> bi)
        else            fail!("unsupported operator #{op}", node)
        end
      elsif a.int? && !b.int? && op == "//"
        ai, bf = a.num.as(Int64), b.num.as(Float64)
        fail!("division by zero", node) if bf == 0.0
        NumV.new((ai // bf).to_i64)
      else
        af, bf = a.num.to_f64, b.num.to_f64
        case op
        when "+"   then NumV.new(af + bf)
        when "-"   then NumV.new(af - bf)
        when "*"   then NumV.new(af * bf)
        when "/"   then NumV.new(af / bf)
        when "//"  then NumV.new(af // bf)
        when "%"   then NumV.new(af % bf)
        when "**"  then NumV.new(af ** bf)
        when "<=>" then NumV.new(af < bf ? -1_i64 : (af > bf ? 1_i64 : 0_i64))
        when "<"   then BoolV.new(af < bf)
        when "<="  then BoolV.new(af <= bf)
        when ">"   then BoolV.new(af > bf)
        when ">="  then BoolV.new(af >= bf)
        else            fail!("unsupported operator #{op}", node)
        end
      end
    rescue ex : DivisionByZeroError | OverflowError | ArgumentError
      fail!(ex.message || "arithmetic error", node)
    end

    # ------------------------------------------------------------------
    # Strings / symbols / macro ids (same method surface)
    # ------------------------------------------------------------------

    private def string_text(v : Value) : String
      case v
      when StrV     then check_string_size(v.value)
      when SymV     then check_string_size(v.name)
      when MacroIdV then check_string_size(v.text)
      else               format_value(v)
      end
    end

    private def interpret_string(recv : Value, name : String, args : Array(Value), named : Array(NamedV), block : CallBlock?, node : Syntax::Node?) : Value
      res = interpret_string_raw(recv, name, args, named, block, node)
      if res.is_a?(StrV)
        case recv
        when MacroIdV then MacroIdV.new(res.value)
        when SymV     then SymV.new(res.value)
        else               res
        end
      else
        res
      end
    end

    private def interpret_string_raw(recv : Value, name : String, args : Array(Value), named : Array(NamedV), block : CallBlock?, node : Syntax::Node?) : Value
      s = string_text(recv)
      arg0 = -> { args.first? || fail!("wrong number of arguments for '#{name}'", node) }
      str0 = -> { string_text(arg0.call) }
      char_or_str = ->(v : Value) { v.is_a?(CharV) ? v.value.to_s : string_text(v) }
      char_or_str0 = -> { char_or_str.call(arg0.call) }
      case name
      when "size"     then NumV.new(s.size.to_i64)
      when "bytesize" then NumV.new(s.bytesize.to_i64)
      when "empty?"   then BoolV.new(s.empty?)
      when "+"
        rhs = char_or_str0.call
        fail!("macro expansion exceeded #{@max_output} bytes", node) if s.bytesize.to_i64 + rhs.bytesize.to_i64 > @max_output
        StrV.new(s + rhs)
      when "*"
        n = arg0.call
        fail!("unsupported argument for '*'", node) unless n.is_a?(NumV)
        count = n.num.to_i64
        fail!("negative count for '*'", node) if count < 0
        bytes = s.bytesize.to_i64
        if bytes > 0 && count > @max_output.to_i64 // bytes
          fail!("macro expansion exceeded #{@max_output} bytes", node)
        end
        StrV.new(bytes == 0 || count == 0 ? "" : s * count.to_i)
      when "<<"
        rhs = char_or_str0.call
        fail!("macro expansion exceeded #{@max_output} bytes", node) if s.bytesize.to_i64 + rhs.bytesize.to_i64 > @max_output
        StrV.new(s + rhs)
      when "<=>" then NumV.new((s <=> str0.call).to_i64)
      when "<"   then BoolV.new(s < str0.call)
      when "<="  then BoolV.new(s <= str0.call)
      when ">"   then BoolV.new(s > str0.call)
      when ">="  then BoolV.new(s >= str0.call)
      when "=~"
        if (a = args.first?).is_a?(RegexV)
          BoolV.new(!!(s =~ to_regex(a, node)))
        else
          BoolV.new(false)
        end
      when "starts_with?" then BoolV.new(s.starts_with?(char_or_str0.call))
      when "ends_with?"   then BoolV.new(s.ends_with?(char_or_str0.call))
      when "includes?"    then BoolV.new(s.includes?(char_or_str0.call))
      when "upcase"       then StrV.new(s.upcase)
      when "downcase"     then StrV.new(s.downcase)
      when "capitalize"   then StrV.new(s.capitalize)
      when "titleize"     then StrV.new(s.titleize)
      when "camelcase"
        lower = named.find { |e| e.name == "lower" }.try(&.value.truthy?) || false
        StrV.new(s.camelcase(lower: lower))
      when "underscore"
        t = s.gsub(/([A-Z]+)([A-Z][a-z])/) { "#{$1}_#{$2}" }
          .gsub(/([a-z\d])([A-Z])/) { "#{$1}_#{$2}" }
          .gsub('-', '_').downcase
        StrV.new(t)
      when "identify" then StrV.new(s.tr(":", "_"))
      when "gsub"
        case (a = arg0.call)
        when RegexV
          re = to_regex(a, node)
          if block
            res = s.gsub(re) do |match_str, md|
              step!(node)
              groups = md.to_a.map { |g| g ? StrV.new(g).as(Value) : NilV.new.as(Value) }
              eval_block(block, [StrV.new(match_str).as(Value), ArrV.new(groups).as(Value)]).to_macro_id
            end
            StrV.new(check_string_size(res))
          else
            rep = args[1]?.try { |v| string_text(v) } || ""
            begin
              StrV.new(check_string_size(s.gsub(re, rep)))
            rescue ex : IndexError | ArgumentError
              fail!(ex.message || "invalid gsub replacement", node)
            end
          end
        else
          rep = args[1]?.try { |v| string_text(v) } || ""
          StrV.new(check_string_size(s.gsub(string_text(a), rep)))
        end
      when "tr"
        rep = args[1]?.try { |v| string_text(v) } || ""
        StrV.new(s.tr(str0.call, rep))
      when "split"
        if args.empty?
          ArrV.new(s.split.map { |p| StrV.new(p).as(Value) }, MacroIdV.new("::String"))
        else
          a = arg0.call
          parts = a.is_a?(RegexV) ? s.split(to_regex(a, node)) : s.split(char_or_str.call(a))
          ArrV.new(parts.map { |p| StrV.new(p).as(Value) }, MacroIdV.new("::String"))
        end
      when "strip" then StrV.new(s.strip)
      when "ljust", "rjust"
        raw = args[0]?.try(&.as?(NumV)).try(&.num.to_i64) || 0_i64
        fail!("macro expansion exceeded #{@max_output} bytes", node) if raw > @max_output
        n = raw <= 0 ? 0 : raw.to_i
        pad = args[1]?.try { |v| string_text(v).each_char.first? || ' ' } || ' '
        name == "ljust" ? StrV.new(s.ljust(n, pad)) : StrV.new(s.rjust(n, pad))
      when "lstrip" then StrV.new(s.lstrip)
      when "rstrip" then StrV.new(s.rstrip)
      when "chars"  then ArrV.new(s.each_char.to_a.map { |c| CharV.new(c).as(Value) }, MacroIdV.new("::Char"))
      when "lines"  then ArrV.new(s.lines.map { |l| StrV.new(l).as(Value) }, MacroIdV.new("::String"))
      when "to_i"
        base = args[0]?.try(&.as?(NumV)).try(&.num.to_i) || 10
        begin
          s.to_i64?(base).try { |n| NumV.new(n).as(Value) } || fail!("can't convert #{s.inspect} to Int64", node)
        rescue ex : ArgumentError
          fail!(ex.message || "invalid base for to_i", node)
        end
      when "to_f"    then s.to_f64?.try { |n| NumV.new(n).as(Value) } || fail!("can't convert #{s.inspect} to Float64", node)
      when "to_sym"  then SymV.new(s)
      when "chomp"   then StrV.new(s.chomp)
      when "reverse" then StrV.new(s.reverse)
      when "index"   then s.index(char_or_str0.call).try { |i| NumV.new(i.to_i64).as(Value) } || NilV.new
      when "rindex"  then s.rindex(char_or_str0.call).try { |i| NumV.new(i.to_i64).as(Value) } || NilV.new
      when "count"
        target = char_or_str0.call
        NumV.new(s.count { |c| c.to_s == target }.to_i64)
      when "sub"
        rep = args[1]?.try { |v| string_text(v) } || ""
        StrV.new(s.sub(str0.call, rep))
      when "[]"
        i = arg0.call
        case i
        when NumV
          idx = i.num.to_i
          c = s.each_char.to_a[idx]?
          c ? StrV.new(c.to_s) : NilV.new
        when RangeV
          chars = s.each_char.to_a
          range = range_to_index_range(i, node)
          sliced = chars[range]?
          sliced ? StrV.new(sliced.join) : NilV.new
        when RegexV
          re = to_regex(i, node)
          (m = re.match(s)) ? StrV.new(m[0]) : NilV.new
        else
          s.includes?(string_text(i)) ? StrV.new(string_text(i)) : NilV.new
        end
      else
        fail!("unsupported method #{recv.class_desc}##{name}", node)
      end
    end

    private def to_regex(v : RegexV, node : Syntax::Node? = nil) : Regex
      text = v.text
      options = Regex::Options.new(0)
      if text.starts_with?('/') && (close = text.rindex('/')) && close > 0
        source = text[1...close]
        text[(close + 1)..].each_char do |f|
          case f
          when 'i' then options |= Regex::Options::IGNORE_CASE
          when 'm' then options |= Regex::Options::MULTILINE
          when 'x' then options |= Regex::Options::EXTENDED
          end
        end
      else
        source = text
      end
      Regex.new(source, options)
    rescue ex : ArgumentError
      fail!("invalid regex: #{ex.message}", node)
    end

    private def interpret_char(recv : CharV, name : String, args : Array(Value), node : Syntax::Node?) : Value
      c = recv.value
      case name
      when "ord", "to_i" then NumV.new(c.ord.to_i64)
      when "upcase"      then CharV.new(c.upcase)
      when "downcase"    then CharV.new(c.downcase)
      when "+"
        str = args.first?
        if str.is_a?(NumV)
          begin
            CharV.new((c.ord + str.num.to_i).chr)
          rescue ex : ArgumentError
            fail!("invalid char codepoint: #{ex.message}", node)
          end
        else
          buf = BoundedOutput.new(@max_output.to_i64, @max_output)
          buf << c
          str.try(&.macro_to_s(buf))
          StrV.new(buf.to_s)
        end
      else fail!("unsupported method CharLiteral##{name}", node)
      end
    end

    # ------------------------------------------------------------------
    # Array / Tuple
    # ------------------------------------------------------------------

    private def elems_of(v : Value) : Array(Value)
      v.is_a?(ArrV) || v.is_a?(TupV) ? (v.is_a?(ArrV) ? v.elems : v.as(TupV).elems) : [] of Value
    end

    private def interpret_array(recv : Value, name : String, args : Array(Value), block : CallBlock?, node : Syntax::Node?) : Value
      elems = elems_of(recv)
      tuple = recv.is_a?(TupV)
      wrap = ->(es : Array(Value)) { tuple ? TupV.new(es).as(Value) : ArrV.new(es).as(Value) }
      case name
      when "of"
        recv.is_a?(ArrV) ? (recv.of || NopV.new.as(Value)) : fail!("unsupported method TupleLiteral#of", node)
      when "size"   then NumV.new(elems.size.to_i64)
      when "empty?" then BoolV.new(elems.empty?)
      when "first"  then elems.first? || NilV.new
      when "last"   then elems.last? || NilV.new
      when "[]"
        if args.size == 2
          from = args[0].as?(NumV) || fail!("expected first argument to [] to be a number", node)
          count = args[1].as?(NumV) || fail!("expected second argument to [] to be a number", node)
          sliced = elems[from.num.to_i, count.num.to_i]?
          sliced ? wrap.call(sliced) : NilV.new
        else
          i = args.first? || fail!("wrong number of arguments for '[]'", node)
          case i
          when NumV
            elems[i.num.to_i]? || NilV.new
          when RangeV
            range = range_to_index_range(i, node)
            sliced = elems[range]?
            sliced ? wrap.call(sliced) : NilV.new
          else
            fail!("unsupported index for []", node)
          end
        end
      when "[]="
        fail!("wrong number of arguments for '[]='", node) unless args.size == 2
        i = args[0]
        fail!("unsupported index for []=", node) unless i.is_a?(NumV)
        idx = i.num.to_i
        idx += elems.size if idx < 0
        fail!("index out of bounds (index: #{idx}, size: #{elems.size})", node) unless 0 <= idx < elems.size
        elems[idx] = args[1]
        args[1]
      when "<<", "push"
        fail!("wrong number of arguments for '#{name}'", node) unless args.size == 1
        fail_collection!(elems.size.to_i64 + 1, node)
        elems << args[0]
        recv
      when "unshift"
        fail!("wrong number of arguments for 'unshift'", node) unless args.size == 1
        fail_collection!(elems.size.to_i64 + 1, node)
        elems.unshift(args[0])
        recv
      when "clear"
        fail!("unsupported method TupleLiteral#clear", node) if recv.is_a?(TupV)
        elems.clear
        recv
      when "+"
        other = args.first? || fail!("wrong number of arguments for '+'", node)
        fail!("can't add #{other.class_desc}", node) unless other.is_a?(ArrV) || other.is_a?(TupV)
        other_elems = elems_of(other)
        fail_collection!(elems.size.to_i64 + other_elems.size.to_i64, node)
        wrap.call(elems + other_elems)
      when "-"
        other = args.first? || fail!("wrong number of arguments for '-'", node)
        other_elems = elems_of(other)
        wrap.call(elems.reject { |e| other_elems.any? { |o| Macros.value_equals?(e, o) } })
      when "*"
        n = args.first?
        fail!("unsupported argument for '*'", node) unless n.is_a?(NumV)
        count = n.num.to_i64
        fail!("negative count for '*'", node) if count < 0
        width = elems.size.to_i64
        if width > 0 && count > MAX_COLLECTION_SIZE.to_i64 // width
          fail!("macro collection exceeded #{MAX_COLLECTION_SIZE} elements", node)
        end
        if width == 0 || count == 0
          wrap.call([] of Value)
        else
          wrap.call(elems * count.to_i)
        end
      when "includes?"
        a = args.first?
        BoolV.new(a ? elems.any? { |e| Macros.value_equals?(e, a) } : false)
      when "join"
        sep = args.first?.try { |v| v.to_macro_id } || ", "
        StrV.new(format_join_elements(elems, sep, node))
      when "to_a"
        ArrV.new(elems.dup)
      when "splat"
        suffix = args.first?.try { |v| string_text(v) } || ""
        MacroIdV.new(elems.empty? ? "" : format_elements(elems, ", ", suffix, node))
      when "splat_index"
        idx = elems.index { |e| e.is_a?(NodeV) && e.desc == "Splat" }
        idx ? NumV.new(idx.to_i64) : NilV.new
      when "double_splat"
        elems.find { |e| e.is_a?(NodeV) && e.desc == "DoubleSplat" } || NilV.new
      when "index"
        a = args.first?
        if block
          found = elems.index { |e| eval_block(block, [e]).truthy? }
        else
          found = a ? elems.index { |e| Macros.value_equals?(e, a) } : nil
        end
        found ? NumV.new(found.to_i64) : NilV.new
      when "each"
        need_block!(name, block, node)
        elems.each_with_index do |e, i|
          step!(node)
          eval_block(block.not_nil!, [e, NumV.new(i.to_i64)]).as(Value)
        end
        NilV.new
      when "each_with_index"
        need_block!(name, block, node)
        elems.each_with_index do |e, i|
          step!(node)
          eval_block(block.not_nil!, [e, NumV.new(i.to_i64)]).as(Value)
        end
        NilV.new
      when "map"
        need_block!(name, block, node)
        wrap.call(elems.map { |e| step!(node); eval_block(block.not_nil!, [e]).as(Value) })
      when "map_with_index"
        need_block!(name, block, node)
        wrap.call(elems.map_with_index { |e, i| step!(node); eval_block(block.not_nil!, [e, NumV.new(i.to_i64)]).as(Value) })
      when "select"
        need_block!(name, block, node)
        wrap.call(elems.select { |e| step!(node); eval_block(block.not_nil!, [e]).as(Value).truthy? })
      when "reject"
        need_block!(name, block, node)
        wrap.call(elems.reject { |e| step!(node); eval_block(block.not_nil!, [e]).as(Value).truthy? })
      when "find"
        need_block!(name, block, node)
        found = elems.find { |e| step!(node); eval_block(block.not_nil!, [e]).as(Value).truthy? }
        found || NilV.new
      when "any?"
        if block
          BoolV.new(elems.any? { |e| step!(node); eval_block(block, [e]).truthy? })
        else
          a = args.first?
          BoolV.new(a ? elems.any? { |e| Macros.value_equals?(e, a) } : elems.any?(&.truthy?))
        end
      when "all?"
        if block
          BoolV.new(elems.all? { |e| step!(node); eval_block(block, [e]).truthy? })
        else
          a = args.first?
          BoolV.new(a ? elems.all? { |e| Macros.value_equals?(e, a) } : elems.all?(&.truthy?))
        end
      when "none?"
        BoolV.new(block ? elems.none? { |e| step!(node); eval_block(block, [e]).truthy? } : elems.none?(&.truthy?))
      when "max_of", "min_of", "sum"
        need_block!(name, block, node)
        best : Value? = nil
        best_key : {Float64, String}? = nil
        elems.each do |e|
          step!(node)
          k = eval_block(block, [e])
          kk = sort_key(k, node)
          if best_key.nil? || (name == "max_of" ? kk > best_key.not_nil! : kk < best_key.not_nil!)
            best_key = kk
            best = k
          end
        end
        best || NilV.new
      when "reduce"
        need_block!(name, block, node)
        acc : Value = args.first? || elems.first? || NilV.new
        start = args.empty? ? 1 : 0
        (elems[start..]? || [] of Value).each do |e|
          step!(node)
          acc = eval_block(block, [acc, e])
        end
        acc
      when "sort"
        wrap.call(sort_elems(elems.dup, node))
      when "sort_by"
        need_block!(name, block, node)
        keyed = elems.map { |e| PairV.new(e, eval_block(block, [e])) }
        keyed.sort_by! { |e| sort_key(e.value, node) }
        wrap.call(keyed.map(&.key))
      when "uniq"
        dedup = [] of Value
        elems.each do |e|
          dedup << e unless dedup.any? { |o| Macros.value_equals?(o, e) }
        end
        wrap.call(dedup)
      when "reverse"
        wrap.call(elems.reverse)
      when "flatten"
        flat = [] of Value
        flatten_into(elems, flat, node, Set(UInt64).new)
        wrap.call(flat)
      when "first?"
        elems.first? || NilV.new
      else
        fail!("unsupported method #{recv.class_desc}##{name}", node)
      end
    end

    private def range_to_index_range(r : RangeV, node : Syntax::Node?) : Range(Int32?, Int32?)
      from = case f = r.from
             when NilV, NopV then nil
             when NumV       then f.num.to_i
             else                 fail!("range start must be a number", node)
             end
      to = case t = r.to
           when NilV, NopV then nil
           when NumV       then t.num.to_i
           else                 fail!("range end must be a number", node)
           end
      Range.new(from, to, r.exclusive)
    end

    private def format_join_elements(elems : Array(Value), sep : String, node : Syntax::Node?) : String
      buf = BoundedOutput.new(@max_output.to_i64, @max_output)
      elems.each_with_index do |e, i|
        step!(node)
        buf << sep unless i.zero?
        buf << e.to_macro_id
      end
      buf.to_s
    end

    private def format_elements(elems : Array(Value), sep : String, suffix : String, node : Syntax::Node?) : String
      # Use one buffer so element, separator, and suffix bytes all count
      # against the same limit.
      buf = BoundedOutput.new(@max_output.to_i64, @max_output)
      elems.each_with_index do |e, i|
        step!(node)
        buf << sep unless i.zero?
        e.macro_to_s(buf)
      end
      buf << suffix
      buf.to_s
    end

    private def sort_key(v : Value, node : Syntax::Node?) : {Float64, String}
      case v
      when NumV then {v.num.to_f64, ""}
      else           {0.0, string_text(v)}
      end
    end

    private def sort_elems(elems : Array(Value), node : Syntax::Node?) : Array(Value)
      elems.sort_by! { |e| sort_key(e, node) }
    end

    private def fail_collection!(size : Int64, node : Syntax::Node?) : Nil
      if size > MAX_COLLECTION_SIZE
        fail!("macro collection exceeded #{MAX_COLLECTION_SIZE} elements", node)
      end
    end

    private def flatten_into(elems : Array(Value), dest : Array(Value), node : Syntax::Node?, seen : Set(UInt64), depth : Int32 = 0) : Nil
      fail!("macro value nesting exceeded #{Macros::MAX_WALK_DEPTH}", node) if depth > Macros::MAX_WALK_DEPTH
      elems.each do |e|
        step!(node)
        if e.is_a?(ArrV) || e.is_a?(TupV)
          fail!("cyclic macro value", node) unless seen.add?(e.object_id)
          begin
            flatten_into(elems_of(e), dest, node, seen, depth + 1)
          ensure
            seen.delete(e.object_id)
          end
        else
          fail_collection!(dest.size.to_i64 + 1, node)
          dest << e
        end
      end
    end

    private def need_block!(name : String, block : CallBlock?, node : Syntax::Node?) : Nil
      fail!("'#{name}' requires a block", node) unless block
    end

    def eval_block(blk : CallBlock?, values : Array(Value)) : Value
      block = blk || fail!("block required")
      if (implicit = block.implicit_node)
        prev = @implicit_obj
        @implicit_obj = values[0]? || NilV.new
        begin
          return eval(implicit)
        ensure
          @implicit_obj = prev
        end
      end
      names = block.params
      if si = block.splat_index
        names.each_with_index do |n, i|
          if i < si
            @vars[n] = values[i]? || NilV.new
          elsif i == si
            @vars[n] = TupV.new(values[si..]? || [] of Value)
          else
            break
          end
        end
      else
        names.each_with_index do |n, i|
          @vars[n] = values[i]? || NopV.new
        end
      end
      last : Value = NopV.new
      if body = block.body
        eval_children(body) { |c| last = eval(c) }
      end
      last
    end

    # ------------------------------------------------------------------
    # Hash / NamedTuple
    # ------------------------------------------------------------------

    private def interpret_hash(recv : HashV, name : String, args : Array(Value), block : CallBlock?, node : Syntax::Node?) : Value
      entries = recv.entries
      case name
      when "of_key"   then recv.of.try(&.key) || NopV.new.as(Value)
      when "of_value" then recv.of.try(&.value) || NopV.new.as(Value)
      when "size"     then NumV.new(entries.size.to_i64)
      when "empty?"   then BoolV.new(entries.empty?)
      when "keys"     then ArrV.new(entries.map(&.key.as(Value)))
      when "values"   then ArrV.new(entries.map(&.value))
      when "to_a"     then ArrV.new(entries.map { |e| TupV.new([e.key, e.value]).as(Value) })
      when "has_key?"
        a = args.first?
        BoolV.new(a ? entries.any? { |e| Macros.value_equals?(e.key, a) } : false)
      when "[]"
        a = args.first? || fail!("wrong number of arguments for '[]'", node)
        hit = entries.find { |e| Macros.value_equals?(e.key, a) }
        hit ? hit.value : NilV.new
      when "[]="
        fail!("wrong number of arguments for '[]='", node) unless args.size == 2
        if (hit = entries.index { |e| Macros.value_equals?(e.key, args[0]) })
          entries[hit] = PairV.new(args[0], args[1])
        else
          entries << PairV.new(args[0], args[1])
        end
        args[1]
      when "clear"
        fail!("wrong number of arguments for 'clear'", node) unless args.empty?
        entries.clear
        recv
      when "each"
        need_block!(name, block, node)
        entries.each do |e|
          step!(node)
          eval_block(block, [e.key, e.value])
        end
        NilV.new
      when "map"
        need_block!(name, block, node)
        ArrV.new(entries.map { |e| step!(node); eval_block(block, [e.key, e.value]).as(Value) })
      when "each_with_index"
        need_block!(name, block, node)
        entries.each_with_index do |e, i|
          step!(node)
          eval_block(block, [e.key, e.value, NumV.new(i.to_i64)])
        end
        NilV.new
      else
        fail!("unsupported method HashLiteral##{name}", node)
      end
    end

    private def interpret_ntuple(recv : NTupV, name : String, args : Array(Value), block : CallBlock?, node : Syntax::Node?) : Value
      entries = recv.entries
      case name
      when "size"   then NumV.new(entries.size.to_i64)
      when "empty?" then BoolV.new(entries.empty?)
      when "keys"   then ArrV.new(entries.map { |e| MacroIdV.new(e.name).as(Value) })
      when "values" then ArrV.new(entries.map(&.value))
      when "to_a"   then ArrV.new(entries.map { |e| TupV.new([MacroIdV.new(e.name).as(Value), e.value]).as(Value) })
      when "to_h"   then HashV.new(entries.map { |e| PairV.new(SymV.new(e.name), e.value) })
      when "has_key?"
        a = args.first?
        key = a.is_a?(SymV) ? a.name : a.try { |v| string_text(v) }
        BoolV.new(key ? entries.any? { |e| e.name == key } : false)
      when "[]"
        a = args.first? || fail!("wrong number of arguments for '[]'", node)
        key = a.is_a?(SymV) ? a.name : string_text(a)
        entries.find { |e| e.name == key }.try(&.value) || NilV.new
      when "[]="
        fail!("wrong number of arguments for '[]='", node) unless args.size == 2
        a = args[0]
        key = a.is_a?(SymV) ? a.name : string_text(a)
        if (hit = entries.index { |e| e.name == key })
          entries[hit] = NamedV.new(key, args[1])
        else
          entries << NamedV.new(key, args[1])
        end
        args[1]
      when "each"
        need_block!(name, block, node)
        entries.each do |e|
          step!(node)
          eval_block(block, [MacroIdV.new(e.name), e.value])
        end
        NilV.new
      when "map"
        need_block!(name, block, node)
        ArrV.new(entries.map { |e| step!(node); eval_block(block, [MacroIdV.new(e.name), e.value]).as(Value) })
      when "double_splat"
        fail!("wrong number of arguments for 'double_splat' (given #{args.size}, expected 0..1)", node) if args.size > 1
        trailing = ""
        if arg = args.first?
          fail!("argument to double_splat must be a StringLiteral, not #{arg.class_desc}", node) unless arg.is_a?(StrV)
          trailing = arg.value unless entries.empty?
        end
        buf = BoundedOutput.new(@max_output.to_i64, @max_output)
        entries.each_with_index do |e, i|
          step!(node)
          buf << ", " if i > 0
          buf << format_named_key(e.name) << ": "
          e.value.macro_to_s(buf)
        end
        buf << trailing
        MacroIdV.new(buf.to_s)
      else
        fail!("unsupported method NamedTupleLiteral##{name}", node)
      end
    end

    private def format_named_key(name : String) : String
      unquoted = if name.size >= 2 && name.starts_with?('"') && name.ends_with?('"')
                   Converter.unescape(name[1..-2])
                 else
                   name
                 end
      Symbol.quote_for_named_argument(unquoted)
    end

    # ------------------------------------------------------------------
    # Range
    # ------------------------------------------------------------------

    private def interpret_range(recv : RangeV, name : String, args : Array(Value), block : CallBlock?, node : Syntax::Node?) : Value
      case name
      when "begin"         then recv.from
      when "end"           then recv.to
      when "excludes_end?" then BoolV.new(recv.exclusive)
      when "includes?", "covers?"
        a = args.first? || return BoolV.new(false)
        elems = recv.to_a || fail!("can't iterate #{recv.class_desc}", node)
        BoolV.new(elems.any? { |e| Macros.value_equals?(e, a) })
      when "each", "map", "select", "reject", "to_a"
        elems = recv.to_a || fail!("can't iterate #{recv.class_desc}", node)
        case name
        when "to_a" then ArrV.new(elems)
        when "each"
          need_block!(name, block, node)
          elems.each { |e| step!(node); eval_block(block.not_nil!, [e]).as(Value) }
          NilV.new
        when "map"
          need_block!(name, block, node)
          ArrV.new(elems.map { |e| step!(node); eval_block(block.not_nil!, [e]).as(Value) })
        when "select"
          need_block!(name, block, node)
          ArrV.new(elems.select { |e| step!(node); eval_block(block.not_nil!, [e]).as(Value).truthy? })
        else
          need_block!(name, block, node)
          ArrV.new(elems.reject { |e| step!(node); eval_block(block.not_nil!, [e]).as(Value).truthy? })
        end
      else
        fail!("unsupported method RangeLiteral##{name}", node)
      end
    end

    # ------------------------------------------------------------------
    # Node wrappers: structural accessors per compiler class
    # ------------------------------------------------------------------

    private def node_child(v : NodeV, field : Syntax::Field) : Value
      n = v.node.field(field)
      n ? convert(n) : NopV.new.as(Value)
    end

    private def interpret_path(recv : PathV, name : String, args : Array(Value), node : Syntax::Node?) : Value
      case name
      when "names"
        return ArrV.new(recv.names.map { |s| MacroIdV.new(s).as(Value) })
      when "global?"
        return BoolV.new(recv.global)
      when "name"
        return MacroIdV.new(recv.names.last? || "")
      when "types"
        no_args!(name, args, node)
        return ArrV.new([recv.as(Value)])
      end
      fail!("unsupported method Path##{name}", node)
    end

    private def convert_body(n : Syntax::Node?) : Value
      return NopV.new unless n
      case n.kind
      when .then?
        kids = n.named_children
        return NopV.new if kids.empty?
        return kids.size == 1 ? convert(kids[0]) : NodeV.new(n, "Expressions")
      when .else?
        if body = n.field(Syntax::Field::Body)
          return convert_body(body)
        end
        kids = n.named_children
        return NopV.new if kids.empty?
        return kids.size == 1 ? convert(kids[0]) : NodeV.new(n, "Expressions")
      when .expressions?
        kids = n.named_children
        return NopV.new if kids.empty?
        return kids.size == 1 ? convert(kids[0]) : NodeV.new(n, "Expressions")
      else
        convert(n)
      end
    end

    private def convert_var_or_expr(n : Syntax::Node?) : Value
      return NopV.new unless n
      n.kind.identifier? ? NodeV.new(n, "Var").as(Value) : convert(n)
    end

    private def index_call_parts(n : Syntax::Node) : {Array(Syntax::Node), Array(Syntax::Node)}
      list = n.field(Syntax::Field::Arguments)
      raw = list ? list.named_children : n.named_children[1..].reject(&.kind.operator?)
      pos = [] of Syntax::Node
      named = [] of Syntax::Node
      raw.each do |c|
        c.kind.named_expr? ? (named << c) : (pos << c)
      end
      {pos, named}
    end

    private def interpret_node(recv : NodeV, name : String, args : Array(Value), block : CallBlock?, node : Syntax::Node?) : Value
      n = recv.node
      case recv.desc
      when "Var", "InstanceVar", "ClassVar", "Global", "Underscore"
        case name
        when "name" then return MacroIdV.new(n.text)
        end
      when "Path"
        case name
        when "names"
          return ArrV.new([MacroIdV.new("Nil").as(Value)]) if n.kind.nilable_type? || n.kind.nilable_constant?
          names = n.text.split("::").reject(&.empty?)
          return ArrV.new(names.map { |s| MacroIdV.new(s).as(Value) })
        when "global?"
          return BoolV.new(n.kind.nilable_type? || n.kind.nilable_constant? ? true : n.text.starts_with?("::"))
        when "name"
          return MacroIdV.new("Nil") if n.kind.nilable_type? || n.kind.nilable_constant?
          return MacroIdV.new(n.text.split("::").reject(&.empty?).last? || n.text)
        when "types"
          no_args!(name, args, node)
          return ArrV.new([recv.as(Value)])
        end
      when "Generic"
        case name
        when "name"
          return PathV.new(["Pointer"], global: true) if n.kind.pointer_type?
          return PathV.new(["Tuple"], global: true) if n.kind.tuple_type?
          return PathV.new(["StaticArray"], global: true) if n.kind.static_array_type?
          base = n.named_child(0)
          return base ? convert(base) : NopV.new
        when "type_vars"
          if n.kind.pointer_type?
            inner = n.named_child(0)
            return ArrV.new(inner ? [convert(inner).as(Value)] : [] of Value)
          elsif n.kind.tuple_type? || n.kind.static_array_type?
            return ArrV.new(n.named_children.map { |c| convert(c) })
          end
          params = n.field(Syntax::Field::Params)
          children = params ? params.named_children : n.named_children[1..]
          return ArrV.new(children.map { |c| convert(c) })
        when "types"
          no_args!(name, args, node)
          return ArrV.new([recv.as(Value)])
        end
      when "Union"
        if name == "types"
          if n.kind.nilable_type? || n.kind.nilable_constant?
            inner = n.named_child(0)
            types = [] of Value
            types << convert(inner) if inner
            types << PathV.new(["Nil"], global: true)
            return ArrV.new(types)
          end
          return ArrV.new(n.named_children.map { |c| convert(c) })
        end
      when "Call"
        if n.kind.assign?
          lhs = n.field(Syntax::Field::Lhs)
          rhs = n.field(Syntax::Field::Rhs)
          if lhs && lhs.kind.index_call?
            pos, named_nodes = index_call_parts(lhs)
            case name
            when "name"
              return MacroIdV.new("[]=")
            when "receiver"
              r = lhs.field(Syntax::Field::Receiver)
              return r ? convert(r) : NopV.new
            when "args"
              vals = pos.map { |c| convert(c).as(Value) }
              vals << convert(rhs) if rhs
              return ArrV.new(vals)
            when "named_args"
              return NopV.new if named_nodes.empty?
              return ArrV.new(named_nodes.map { |c| NodeV.new(c, "NamedArgument").as(Value) })
            when "block", "block_arg"
              return NopV.new
            end
          end
        end
        case name
        when "name"
          if n.kind.index_call?
            nilable = n.children.any? { |c| !c.named? && c.type == "]?" }
            return MacroIdV.new(nilable ? "[]?" : "[]")
          end
          m = n.field(Syntax::Field::Method)
          if m
            return MacroIdV.new(m.text)
          elsif n.kind.implicit_object_call?
            return MacroIdV.new(n.text.lchop('.'))
          else
            return MacroIdV.new(n.named_child(0).try(&.text) || n.text)
          end
        when "args"
          if n.kind.index_call?
            pos, _ = index_call_parts(n)
            return ArrV.new(pos.map { |c| convert(c) })
          end
          a = n.field(Syntax::Field::Arguments)
          return ArrV.new((a.try(&.named_children) || [] of Syntax::Node).reject(&.kind.named_expr?).map { |c| convert(c) })
        when "named_args"
          named_nodes = if n.kind.index_call?
                          _, nn = index_call_parts(n)
                          nn
                        else
                          a = n.field(Syntax::Field::Arguments)
                          (a.try(&.named_children) || [] of Syntax::Node).select(&.kind.named_expr?)
                        end
          return NopV.new if named_nodes.empty?
          return ArrV.new(named_nodes.map { |c| NodeV.new(c, "NamedArgument").as(Value) })
        when "receiver"
          r = n.field(Syntax::Field::Receiver)
          return r ? convert(r) : NopV.new
        when "block"
          b = n.field(Syntax::Field::Block)
          return b ? NodeV.new(b, "Block") : NopV.new
        when "block_arg"
          b = n.named_children.find(&.kind.block_argument?) ||
              n.named_children.find(&.kind.argument_list?).try(&.named_children).try(&.find(&.kind.block_argument?))
          ioc = b.try(&.named_children).try(&.find(&.kind.implicit_object_call?))
          return ioc ? MacroIdV.new((ioc.field_text(Syntax::Field::Method) || ioc.text).lstrip('.')) : NopV.new
        end
      when "Arg"
        case name
        when "name"
          ext = n.field_text(Syntax::Field::ExternName) || n.field_text(Syntax::Field::Name) || n.named_child(0).try(&.text) || ""
          return MacroIdV.new(ext)
        when "internal_name"
          return MacroIdV.new(n.field_text(Syntax::Field::Name) || n.named_child(0).try(&.text) || "")
        when "default_value" then return node_child(recv, Syntax::Field::Default)
        when "restriction"   then return node_child(recv, Syntax::Field::Type)
        end
      when "Annotation"
        pos, named_ann = annotation_parts(n)
        case name
        when "name"
          c = n.named_children.find(&.kind.constant?) || n.named_child(0)
          return c ? convert(c) : NopV.new
        when "args"
          return TupV.new(pos.map { |c| convert(c).as(Value) })
        when "named_args"
          return NTupV.new(named_ann.map { |(k, v)| NamedV.new(k, convert(v)) })
        when "[]"
          case (a = args.first?)
          when NumV
            i = a.num.to_i
            c = i < 0 ? pos[i + pos.size]? : pos[i]?
            return c ? convert(c) : NilV.new
          when SymV, StrV
            key = a.is_a?(SymV) ? a.name : a.as(StrV).value
            e = named_ann.find { |(k, _)| k == key }
            return e ? convert(e[1]) : NilV.new
          end
        end
      when "VisibilityModifier"
        case name
        when "visibility"
          return SymV.new(n.field_text(Syntax::Field::Visibility) || "public")
        when "exp"
          vis_node = n.field(Syntax::Field::Visibility)
          inner = n.named_children.find { |c| c != vis_node }
          return inner ? convert(inner) : NopV.new
        end
      when "TypeDeclaration"
        case name
        when "var"
          v = n.field(Syntax::Field::Var) || n.named_child(0)
          return NopV.new unless v
          if v.kind.instance_var? || v.kind.class_var?
            return convert(v)
          end
          return MacroIdV.new(v.text, from_caller?(v) ? v.range : nil)
        when "type"
          t = n.field(Syntax::Field::Type)
          return t ? convert(t) : NopV.new
        when "value"
          val = n.field(Syntax::Field::Value)
          return val ? convert(val) : NopV.new
        end
      when "Assign"
        case name
        when "target" then return convert_var_or_expr(n.field(Syntax::Field::Lhs))
        when "value"  then return node_child(recv, Syntax::Field::Rhs)
        end
      when "OpAssign"
        case name
        when "target" then return convert_var_or_expr(n.field(Syntax::Field::Lhs))
        when "value"  then return node_child(recv, Syntax::Field::Rhs)
        when "op"     then return MacroIdV.new(Converter.op_assign_operator(n))
        end
      when "Block"
        case name
        when "body"
          b = n.field(Syntax::Field::Body) || n.named_children.find(&.kind.expressions?)
          return convert_body(b)
        when "args"
          params = [] of Value
          n.named_children.each do |c|
            if c.kind.block_param?
              params << MacroIdV.new(c.field_text(Syntax::Field::Name) || c.text).as(Value)
            elsif c.kind.param_list?
              c.named_children.each do |p|
                params << MacroIdV.new(p.field_text(Syntax::Field::Name) || p.named_child(0).try(&.text) || p.text).as(Value)
              end
            end
          end
          return ArrV.new(params)
        when "splat_index"
          idx : Int32? = nil
          i = 0
          n.named_children.each do |c|
            if c.kind.block_param?
              i += 1
            elsif c.kind.param_list?
              c.named_children.each do |p|
                if p.kind.splat_param?
                  idx = i
                end
                i += 1
              end
            end
          end
          return idx ? NumV.new(idx.to_i64) : NilV.new
        end
      when "NamedArgument"
        case name
        when "name"  then return MacroIdV.new(Converter.named_key(n))
        when "value" then return convert(Converter.named_value(n))
        end
      when "Def", "External"
        case name
        when "name"
          return MacroIdV.new(n.field_text(Syntax::Field::Name) || "")
        when "args"
          # Crystal's `Def#args` is positional params plus the splat.
          # `**double_splat` and `&block` are separate.
          return ArrV.new(def_arg_nodes(n).map { |p| NodeV.new(p, "Arg").as(Value) })
        when "body"
          has_handler = n.named_children.any? { |c| c.kind.rescue? || c.kind.else? || c.kind.ensure? }
          return NodeV.new(n, "ExceptionHandler") if has_handler
          return convert_body(n.field(Syntax::Field::Body))
        when "return_type"
          t = n.field(Syntax::Field::Type)
          return t ? convert(t) : NopV.new
        when "receiver"
          # `def self.foo` stores the receiver in `class`, not `receiver`.
          r = n.fields(Syntax::Field::ClassNode).find(&.named?) || n.field(Syntax::Field::Receiver)
          return r ? convert(r) : NopV.new
        when "visibility"
          return SymV.new(def_visibility(n))
        when "abstract?"
          return BoolV.new(n.kind.abstract_method_def?)
        when "splat_index"
          idx = def_arg_nodes(n).index(&.kind.splat_param?)
          return idx ? NumV.new(idx.to_i64) : NilV.new
        when "double_splat"
          ds = def_param_nodes(n).find(&.kind.double_splat_param?)
          return ds ? NodeV.new(ds, "Arg") : NopV.new
        when "block_arg"
          b = def_param_nodes(n).find(&.kind.block_param?)
          return b ? NodeV.new(b, "Arg") : NopV.new
        when "accepts_block?"
          has_block = def_param_nodes(n).any?(&.kind.block_param?)
          body = n.field(Syntax::Field::Body)
          return BoolV.new(has_block || (body ? node_has_yield?(body) : false))
        when "free_vars"
          kids = n.field(Syntax::Field::Forall).try(&.named_children) || [] of Syntax::Node
          return ArrV.new(kids.map { |c| MacroIdV.new(c.text).as(Value) })
        when "annotation"
          fail!("wrong number of arguments for 'annotation' (given #{args.size}, expected 1)", node) unless args.size == 1
          type_val = args[0].as?(TypeNodeV) || fail!("argument to annotation must be a TypeNode, not #{args[0].class_desc}", node)
          hit = preceding_annotations(n).find { |ann| annotation_matches?(ann, type_val) }
          return hit ? NodeV.new(hit, "Annotation") : NilV.new
        when "annotations"
          fail!("wrong number of arguments for 'annotations' (given #{args.size}, expected 0..1)", node) if args.size > 1
          anns = preceding_annotations(n)
          if args.size == 1
            type_val = args[0].as?(TypeNodeV) || fail!("argument to annotations must be a TypeNode, not #{args[0].class_desc}", node)
            anns = anns.select { |ann| annotation_matches?(ann, type_val) }
          end
          return ArrV.new(anns.map { |ann| NodeV.new(ann, "Annotation").as(Value) })
        end
      when "ProcLiteral"
        case name
        when "args", "body", "return_type"
          # delegate to def-like structure
          inner_def = n.named_children.find { |c| c.kind.method_def? || c.kind.block? }
          return NopV.new unless inner_def
          return interpret_node(NodeV.new(inner_def, inner_def.kind.method_def? ? "Def" : "Block"), name == "return_type" ? "type" : name, args, block, node)
        end
      when "If"
        case name
        when "cond" then return node_child(recv, Syntax::Field::Cond)
        when "then"
          if n.kind.unless? || n.kind.modifier_unless?
            return convert_body(n.field(Syntax::Field::Else))
          end
          return convert_body(n.field(Syntax::Field::Then))
        when "else"
          if n.kind.unless? || n.kind.modifier_unless?
            return convert_body(n.field(Syntax::Field::Then))
          end
          return convert_body(n.field(Syntax::Field::Else))
        end
      when "Expressions"
        if name == "expressions"
          if n.kind.begin?
            b = n.field(Syntax::Field::Body)
            return ArrV.new((b ? b.named_children : [] of Syntax::Node).map { |c| convert(c) })
          end
          return ArrV.new(n.named_children.map { |c| convert(c) })
        end
      when "StringInterpolation"
        if name == "pieces" || name == "expressions"
          pieces = n.named_children.map do |c|
            c.kind.literal_content? ? StrV.new(Converter.unescape(c.text)).as(Value) : convert(c)
          end
          return ArrV.new(pieces)
        end
      when "Yield"
        if name == "expressions" || name == "exps"
          arg_list = n.named_children.find(&.kind.argument_list?)
          kids = arg_list ? arg_list.named_children : n.named_children
          return ArrV.new(kids.map { |c| convert(c) })
        end
      when "MacroId"
        # unreachable — MacroId is its own value class
      when "TypeOf"
        if name == "args"
          return ArrV.new(n.named_children.map { |c| convert(c) })
        end
      when "UninitializedVar"
        if n.kind.assign?
          lhs = n.field(Syntax::Field::Lhs)
          rhs = n.field(Syntax::Field::Rhs)
          case name
          when "var"
            return lhs ? (lhs.kind.identifier? ? MacroIdV.new(lhs.text) : convert(lhs)) : NopV.new
          when "type"
            t = rhs.try { |r| r.field(Syntax::Field::Type) || r.named_child(0) }
            return t ? convert(t) : NopV.new
          end
        end
        case name
        when "var"
          v = n.field(Syntax::Field::Var) || n.named_child(0)
          return v ? (v.kind.identifier? ? MacroIdV.new(v.text) : convert(v)) : NopV.new
        when "type"
          t = n.field(Syntax::Field::Type) || n.named_child(1)
          return t ? convert(t) : NopV.new
        end
      when "While"
        case name
        when "cond" then return node_child(recv, Syntax::Field::Cond)
        when "body" then return convert_body(n.field(Syntax::Field::Body))
        end
      when "Rescue"
        if name == "body"
          return convert_body(n.field(Syntax::Field::Body))
        end
      when "ExceptionHandler"
        case name
        when "body"    then return convert_body(n.field(Syntax::Field::Body))
        when "rescues" then return ArrV.new(n.named_children.select(&.kind.rescue?).map { |c| convert(c) })
        end
      end

      # Inherited abstract parent-class dispatch (mirrors crystal/macros/methods.cr).
      if recv.is_a_type?("BinaryOp")
        case name
        when "left"
          left = n.field(Syntax::Field::Lhs) || n.named_children.find { |c| !c.kind.operator? }
          return left ? convert(left) : NopV.new
        when "right"
          right = n.field(Syntax::Field::Rhs) || n.named_children.reverse_each.find { |c| !c.kind.operator? }
          return right ? convert(right) : NopV.new
        end
      elsif recv.is_a_type?("UnaryExpression")
        if name == "exp"
          inner = n.named_children.find { |c| !c.kind.operator? }
          if recv.desc == "PointerOf" || recv.desc == "Out"
            return convert_var_or_expr(inner)
          end
          return inner ? convert(inner) : NopV.new
        end
      elsif recv.is_a_type?("ControlExpression")
        if name == "exp"
          inner = n.named_children.first?
          inner = inner.named_child(0) if inner && inner.kind.argument_list?
          return inner ? convert(inner) : NopV.new
        end
      end

      fail!("unsupported method #{recv.desc}##{name}", node)
    end

    private def def_param_nodes(n : Syntax::Node) : Array(Syntax::Node)
      n.field(Syntax::Field::Params).try(&.named_children) || [] of Syntax::Node
    end

    # Positional parameters and the splat. Comments, `**`, and `&` are left out.
    private def def_arg_nodes(n : Syntax::Node) : Array(Syntax::Node)
      def_param_nodes(n).reject { |p| p.kind.double_splat_param? || p.kind.block_param? || p.kind.comment? }
    end

    private def def_visibility(n : Syntax::Node) : String
      parent = n.parent
      return "public" unless parent && parent.kind.visibility_modifier?
      case parent.field_text(Syntax::Field::Visibility)
      when "private"   then "private"
      when "protected" then "protected"
      else                  "public"
      end
    end

    private def node_has_yield?(node : Syntax::Node) : Bool
      found = false
      node.walk do |c|
        if c.kind.yield?
          found = true
          false
        else
          # A yield inside a nested def belongs to that def.
          c == node || !(c.kind.method_def? || c.kind.abstract_method_def? || c.kind.macro_def?)
        end
      end
      found
    end

    # Annotations are preceding siblings of the def, or of its
    # `visibility_modifier` parent. Comments in between are skipped.
    private def preceding_annotations(n : Syntax::Node) : Array(Syntax::Node)
      anchor = n
      if (parent = n.parent) && parent.kind.visibility_modifier?
        anchor = parent
      end
      found = [] of Syntax::Node
      prev = anchor.prev_sibling
      while prev
        if prev.kind.annotation_node?
          found.unshift(prev)
        elsif prev.kind.comment?
          # skip
        else
          break
        end
        prev = prev.prev_sibling
      end
      found
    end

    private def annotation_matches?(ann : Syntax::Node, type_val : TypeNodeV) : Bool
      c = ann.named_children.find(&.kind.constant?) || ann.named_child(0)
      return false unless c
      text = c.text
      resolved = @host.resolve_path(text)
      if resolved.is_a?(TypeRef)
        return type_val.ref == resolved
      end
      type_name = type_val.ref.to_s
      const_name = text.split("::").reject(&.empty?).last? || text
      bare = type_name.split("::").reject(&.empty?).last? || type_name
      text == type_name || const_name == type_name || const_name == bare
    end

    # Doc comment directly above *n* (or its visibility modifier / annotations),
    # with no blank or code line between them. Returns `""` when *n* is not at
    # the start of its line (e.g. an inline argument on the same line as a call).
    private def node_doc(n : Syntax::Node) : String
      anchor = n
      while (parent = anchor.parent) && parent.kind.visibility_modifier?
        anchor = parent
      end
      tree = anchor.tree
      text = tree.text
      start_byte = anchor.start_byte
      return "" if start_byte > text.bytesize

      index = tree.line_index
      line = index.line_of(start_byte).to_i
      cur_range = index.line_range(line.to_u32)
      return "" if start_byte < cur_range.start

      prefix = text.byte_slice(cur_range.start, start_byte - cur_range.start).strip
      unless prefix.empty? || visibility_prefix?(prefix)
        return ""
      end

      lines = [] of String
      while line > 0
        line -= 1
        r = index.line_range(line.to_u32)
        stripped = text.byte_slice(r.start, r.size).chomp('\r').lstrip
        if stripped.starts_with?('#')
          lines.unshift(stripped.lchop('#').lchop(' '))
        elsif stripped.starts_with?("@[") && stripped.rstrip.ends_with?(']')
          next
        else
          break
        end
      end
      lines.join('\n')
    end

    private def visibility_prefix?(prefix : String) : Bool
      prefix == "private" || prefix == "protected" || prefix == "abstract" ||
        prefix == "private abstract" || prefix == "protected abstract"
    end
  end
end
