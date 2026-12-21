module ClearLS::Macros
  # Converts a CST node into a macro Value *without evaluating it* (the
  # compiler keeps arguments as AST nodes; e.g. an identifier stays a
  # Var/Call node). `host.local?` decides Var vs Call for bare identifiers,
  # like the compiler's var_scopes.
  class Converter
    def initialize(@host : Host, @file : String, @line : Int32)
    end

    def convert(node : Syntax::Node) : Value
      case node.kind
      when .integer?
        raw = node.text
        num = self.class.parse_int(raw)
        NumV.new(num, self.class.normalize_int_text(raw, num))
      when .float_node?
        NumV.new(self.class.parse_float(node.text), node.text)
      when .string_node?
        convert_string(node)
      when .heredoc_start?
        convert_heredoc(node)
      when .chained_string?
        convert_chained_string(node)
      when .symbol_node?
        SymV.new(self.class.symbol_value(node))
      when .char_node?
        CharV.new(self.class.char_value(node.text))
      when .true_node?
        BoolV.new(true)
      when .false_node?
        BoolV.new(false)
      when .nil_node?
        NilV.new
      when .regex_node?
        RegexV.new(self.class.normalize_regex_text(node.text))
      when .array_node?
        of_node = node.field(Syntax::Field::Of)
        of_val : Value? = if of_node
          convert(of_node)
        elsif node.text.starts_with?("%i")
          PathV.new(["Symbol"], global: true)
        elsif node.text.starts_with?("%w")
          PathV.new(["String"], global: true)
        end
        ArrV.new(node.named_children.reject { |c| c == of_node }.map { |c| convert(c) }, of_val)
      when .array_like?
        name_node = node.field(Syntax::Field::Name) || node.named_child(0)
        vals_node = node.named_children.find(&.kind.tuple_node?)
        elems = vals_node ? vals_node.named_children.map { |c| convert(c) } : [] of Value
        ArrV.new(elems, nil, name_node.try { |n| convert(n) })
      when .tuple_node?
        TupV.new(node.named_children.map { |c| convert(c) })
      when .hash_node?
        entries = [] of PairV
        of_key = node.field(Syntax::Field::OfKey)
        of_value = node.field(Syntax::Field::OfValue)
        node.named_children.each do |entry|
          next if entry == of_key || entry == of_value
          if entry.kind.hash_entry?
            entries << PairV.new(convert(entry.named_child(0).not_nil!), convert(entry.named_child(1).not_nil!))
          else
            entries << PairV.new(convert(entry), NilV.new.as(Value))
          end
        end
        of = of_key && of_value ? PairV.new(convert(of_key), convert(of_value)) : nil
        HashV.new(entries, of)
      when .named_tuple?
        entries = [] of NamedV
        node.named_children.each do |entry|
          next unless entry.kind.named_expr?
          entries << NamedV.new(named_key(entry), convert(named_value(entry)))
        end
        NTupV.new(entries)
      when .range_node?
        from = node.field(Syntax::Field::Begin)
        to = node.field(Syntax::Field::End)
        f : Value = from ? convert(from) : NopV.new
        t : Value = to ? convert(to) : NopV.new
        RangeV.new(f, t, node.text.includes?("..."))
      when .identifier?
        name = node.text
        is_var = @host.local?(name) || self.class.local_in_ancestors?(node, name)
        NodeV.new(node, is_var ? "Var" : "Call")
      when .constant?
        NodeV.new(node, "Path")
      when .generic_instance_type?, .generic_type?, .pointer_type?, .tuple_type?, .static_array_type?
        NodeV.new(node, "Generic")
      when .union_type?, .nilable_type?, .nilable_constant?
        NodeV.new(node, "Union")
      when .class_type?
        NodeV.new(node, "Metaclass")
      when .proc_type?
        NodeV.new(node, "ProcNotation")
      when .call?
        NodeV.new(node, call_ast_class(node))
      when .index_call?, .implicit_object_call?, .assign_call?
        NodeV.new(node, "Call")
      when .instance_var?
        NodeV.new(node, "InstanceVar")
      when .class_var?
        NodeV.new(node, "ClassVar")
      when .global_var?, .special_variable?
        NodeV.new(node, "Global")
      when .assign?
        lhs = node.field(Syntax::Field::Lhs)
        rhs = node.field(Syntax::Field::Rhs)
        if rhs && rhs.kind.uninitialized_var?
          NodeV.new(node, "UninitializedVar")
        elsif lhs && lhs.kind.index_call?
          NodeV.new(node, "Call")
        else
          NodeV.new(node, "Assign")
        end
      when .op_assign?
        NodeV.new(node, "OpAssign")
      when .type_declaration?
        NodeV.new(node, "TypeDeclaration")
      when .method_def?, .abstract_method_def?
        NodeV.new(node, "Def")
      when .struct_def?, .class_def?
        NodeV.new(node, "ClassDef")
      when .alias_node?
        NodeV.new(node, "Alias")
      when .annotation_node?
        NodeV.new(node, "Annotation")
      when .block?
        NodeV.new(node, "Block")
      when .block_param?, .param?, .fun_param?
        NodeV.new(node, "Arg")
      when .named_expr?
        NodeV.new(node, "NamedArgument")
      when .splat?, .splat_param?
        NodeV.new(node, "Splat")
      when .double_splat?, .double_splat_param?
        NodeV.new(node, "DoubleSplat")
      when .proc_node?
        NodeV.new(node, "ProcLiteral")
      when .method_proc?
        NodeV.new(node, "ProcPointer")
      when .typeof?
        NodeV.new(node, "TypeOf")
      when .sizeof?
        NodeV.new(node, "SizeOf")
      when .instance_sizeof?
        NodeV.new(node, "InstanceSizeOf")
      when .alignof?
        NodeV.new(node, "AlignOf")
      when .instance_alignof?
        NodeV.new(node, "InstanceAlignOf")
      when .offsetof?
        NodeV.new(node, "OffsetOf")
      when .uninitialized_var?
        NodeV.new(node, "UninitializedVar")
      when .if?, .unless?, .elsif?, .conditional?, .modifier_if?, .modifier_unless?
        NodeV.new(node, "If")
      when .and?
        NodeV.new(node, "And")
      when .or?
        NodeV.new(node, "Or")
      when .not?
        NodeV.new(node, "Not")
      when .while?, .until?
        NodeV.new(node, "While")
      when .case?
        NodeV.new(node, "Case")
      when .yield?
        NodeV.new(node, "Yield")
      when .self_node?
        NodeV.new(node, self.class.type_position?(node) ? "Self" : "Var")
      when .pseudo_constant?
        convert_magic(node)
      when .expressions?
        NodeV.new(node, "Expressions")
      when .underscore?
        NodeV.new(node, "Underscore")
      when .rescue?
        NodeV.new(node, "Rescue")
      when .pointerof?
        NodeV.new(node, "PointerOf")
      when .begin?
        has_handler = node.named_children.any? { |c| c.kind.rescue? || c.kind.else? || c.kind.ensure? }
        NodeV.new(node, has_handler ? "ExceptionHandler" : "Expressions")
      else
        NodeV.new(node, node.kind.to_s.gsub(/(?:^|_)([a-z])/) { $1.upcase })
      end
    end

    private def call_ast_class(node : Syntax::Node) : String
      method = node.field_text(Syntax::Field::Method)
      recv = node.field(Syntax::Field::Receiver)
      case method
      when "as"           then return "Cast"
      when "as?"          then return "NilableCast"
      when "is_a?"        then return "IsA"
      when "nil?"         then return "IsA" if recv && !node.field(Syntax::Field::Arguments)
      when "responds_to?" then return "RespondsTo"
      when "include"      then return "Include" unless recv
      when "extend"       then return "Extend" unless recv
      end
      "Call"
    end

    # True when *name* is bound as a parameter in an enclosing `def`, `block`,
    # or `proc` within the same CST (mirrors Crystal's parser var_scopes inside
    # method/block bodies passed as macro arguments).
    def self.local_in_ancestors?(node : Syntax::Node, name : String) : Bool
      cur = node.parent
      while cur
        case cur.kind
        when .method_def?, .abstract_method_def?
          if params = cur.field(Syntax::Field::Params)
            params.named_children.each do |p|
              pname = p.field_text(Syntax::Field::Name) || p.named_child(0).try(&.text)
              return true if pname == name
            end
          end
          return false
        when .block?, .proc_node?
          cur.named_children.each do |c|
            if c.kind.param_list?
              c.named_children.each do |p|
                pname = p.field_text(Syntax::Field::Name) || p.named_child(0).try(&.text)
                return true if pname == name
              end
            elsif c.kind.block_param?
              pname = c.field_text(Syntax::Field::Name) || c.text
              return true if pname == name
            end
          end
        end
        cur = cur.parent
      end
      false
    end

    def self.type_position?(node : Syntax::Node) : Bool
      parent = node.parent || return false
      case parent.kind
      when .type_declaration?, .param?, .block_param?, .fun_param?, .alias_node?, .method_def?, .abstract_method_def?
        parent.field(Syntax::Field::Type) == node
      when .union_type?, .nilable_type?, .pointer_type?, .tuple_type?, .proc_type?, .class_type?, .generic_instance_type?, .generic_type?
        true
      when .param_list?
        gp = parent.parent
        gp ? (gp.kind.generic_instance_type? || gp.kind.generic_type?) : false
      when .array_node?
        parent.field(Syntax::Field::Of) == node
      when .hash_node?
        parent.field(Syntax::Field::OfKey) == node || parent.field(Syntax::Field::OfValue) == node
      else
        false
      end
    end

    private def convert_string(node : Syntax::Node) : Value
      if node.named_children.any?(&.kind.interpolation?)
        pieces = [] of String | Value
        append_string_pieces(node, pieces)
        StringInterpV.new(pieces)
      else
        StrV.new(self.class.string_value(node))
      end
    end

    private def convert_chained_string(node : Syntax::Node) : Value
      if node.named_children.any? { |c| c.named_children.any?(&.kind.interpolation?) }
        pieces = [] of String | Value
        node.named_children.each { |c| append_string_pieces(c, pieces) }
        StringInterpV.new(pieces)
      else
        StrV.new(node.named_children.map { |c| self.class.string_value(c) }.join)
      end
    end

    private def append_string_pieces(node : Syntax::Node, pieces : Array(String | Value)) : Nil
      unless node.named_children.any?(&.kind.interpolation?)
        append_literal_piece(pieces, self.class.string_value(node))
        return
      end
      node.named_children.each do |c|
        case c.kind
        when .literal_content?, .escape_sequence?
          append_literal_piece(pieces, self.class.unescape(c.text))
        when .interpolation?
          inner = c.named_children.first?
          pieces << (inner ? convert(inner) : NopV.new.as(Value))
        end
      end
    end

    private def append_literal_piece(pieces : Array(String | Value), text : String) : Nil
      return if text.empty?
      if (last = pieces.last?).is_a?(String)
        pieces[-1] = last + text
      else
        pieces << text
      end
    end

    private def convert_heredoc(node : Syntax::Node) : Value
      body = Syntax.heredoc_body_for(node)
      return NodeV.new(node, "HeredocStart") unless body
      pieces = self.class.heredoc_pieces(node, body)
      return NodeV.new(node, "HeredocStart") unless pieces
      if pieces.any?(Syntax::Node)
        converted = pieces.map do |p|
          case p
          when String
            p.as(String | Value)
          else
            inner = p.named_children.first?
            (inner ? convert(inner) : NopV.new.as(Value)).as(String | Value)
          end
        end
        StringInterpV.new(converted)
      else
        StrV.new(pieces.join { |p| p.as(String) })
      end
    end

    private def convert_magic(node : Syntax::Node) : Value
      case node.text
      when "__FILE__"     then StrV.new(@file)
      when "__LINE__"     then NumV.new(@line.to_i64)
      when "__DIR__"      then StrV.new(File.dirname(@file))
      when "__END_LINE__" then NumV.new(@line.to_i64)
      else                     NodeV.new(node, "MagicConstant")
      end
    end

    def self.parse_int(text : String) : Int64
      t = text.sub(/_[a-z]+\d*\z/i, "").delete('_')
      t.to_i64(prefix: true)
    rescue
      0_i64
    end

    # Normalizes base prefixes (`0xff`, `0b1010`, `0o755`) and digit
    # separators (`1_000_i64`) to Crystal's canonical `NumberLiteral#to_s`
    # while preserving any explicit type suffix.
    def self.normalize_int_text(raw : String, parsed : Int64) : String
      suffix = raw.match(/(_(?:i8|i16|i32|i64|i128|u8|u16|u32|u64|u128))\z/i).try(&.[1]) || ""
      body = suffix.empty? ? raw : raw[0, raw.size - suffix.size]
      return raw unless body.delete('_').to_i64?(prefix: true) == parsed
      "#{parsed}#{suffix}"
    end

    # Normalizes `%r<delim>body<delim><flags>` to Crystal's `/body/flags`
    # representation (escaping unescaped `/` inside the body).
    def self.normalize_regex_text(text : String) : String
      return text unless text.starts_with?("%r") && text.size >= 4
      open = text[2]
      close = case open
              when '(' then ')'
              when '[' then ']'
              when '{' then '}'
              when '<' then '>'
              else          open
              end
      end_idx = text.rindex(close)
      return text unless end_idx && end_idx > 2
      body = text[3...end_idx]
      flags = text[(end_idx + 1)..]
      escaped = String.build do |io|
        i = 0
        while i < body.size
          c = body[i]
          if c == '\\' && i + 1 < body.size
            io << c << body[i + 1]
            i += 2
          elsif c == '/'
            io << "\\/"
            i += 1
          else
            io << c
            i += 1
          end
        end
      end
      "/#{escaped}/#{flags}"
    end

    def self.parse_float(text : String) : Float64
      t = text.sub(/_f\d+\z/i, "").delete('_')
      t.to_f64
    rescue
      0.0_f64
    end

    # Cooked value of a `string` node (no interpolation): handles `"..."`,
    # `%q(...)`, `%Q(...)`, `%(...)`, and bare `%w(...)` elements.
    def self.string_value(node : Syntax::Node) : String
      text = node.text
      if text.starts_with?("\"")
        unescape(text[1..-2]? || "")
      elsif text.starts_with?("%q") && text.size >= 4
        unescape_raw_percent(text[3..-2]? || "", text[2])
      elsif text.starts_with?("%Q") && text.size >= 4
        unescape(text[3..-2]? || "")
      elsif text.starts_with?('%') && text.size >= 3
        unescape(text[2..-2]? || "")
      else
        unescape_word_elem(text)
      end
    end

    # Unescapes `%q(...)` content: only `\\` and escaped delimiter are processed.
    def self.unescape_raw_percent(s : String, open_delim : Char) : String
      close_delim = case open_delim
                    when '(' then ')'
                    when '[' then ']'
                    when '{' then '}'
                    when '<' then '>'
                    else          open_delim
                    end
      String.build do |io|
        i = 0
        while i < s.size
          c = s[i]
          if c == '\\' && i + 1 < s.size
            n = s[i + 1]
            if n == '\\' || n == open_delim || n == close_delim
              io << n
              i += 2
              next
            end
          end
          io << c
          i += 1
        end
      end
    end

    # Unescapes bare `%w(...)` / `%i(...)` element escapes (`\ `, `\t`, `\n`,
    # `\\`, and escaped delimiters).
    def self.unescape_word_elem(s : String) : String
      String.build do |io|
        i = 0
        while i < s.size
          c = s[i]
          if c == '\\' && i + 1 < s.size
            n = s[i + 1]
            case n
            when ' ', '\t', '\n', '\r', '\\', '(', ')', '[', ']', '{', '}', '<', '>', '|'
              io << n
            else
              io << '\\' << n
            end
            i += 2
          else
            io << c
            i += 1
          end
        end
      end
    end

    # Extracts dedented literal strings and `interpolation` CST nodes from
    # *body_node* using Crystal's closing-delimiter indentation rule.
    def self.heredoc_pieces(start_node : Syntax::Node?, body_node : Syntax::Node) : Array(String | Syntax::Node)?
      quoted = start_node ? start_node.text.ends_with?('\'') : false
      raw = body_node.text
      bytes = raw.to_slice
      base = body_node.start_byte
      end_node = body_node.named_children.reverse_each.find(&.kind.heredoc_end?) || return nil
      end_rel = (end_node.start_byte - base).to_i

      nl : Int32? = nil
      j = end_rel - 1
      while j >= 0
        if bytes[j] == '\n'.ord
          nl = j
          break
        end
        j -= 1
      end
      return [] of String | Syntax::Node unless nl

      indent = end_rel - (nl + 1)
      content_end = nl
      content_end -= 1 if content_end > 0 && bytes[content_end - 1] == '\r'.ord

      interps = [] of {Int32, Int32, Syntax::Node}
      unless quoted
        body_node.named_children.each do |c|
          next unless c.kind.interpolation?
          # Tree-sitter includes leading indentation in the first line's `#{` token.
          hash_off = c.text.byte_index("\#{") || 0
          i_start = (c.start_byte - base).to_i + hash_off
          i_end = (c.end_byte - base).to_i
          next if i_start >= content_end
          interps << {i_start, Math.min(i_end, content_end), c}
        end
      end

      pieces = [] of String | Syntax::Node
      at_line_start = true
      pos = 0

      emit_literal = ->(from : Int32, to : Int32) do
        return if from >= to
        built = String.build do |io|
          p = from
          while p < to
            if at_line_start
              if bytes[p] == '\n'.ord
                io << '\n'
                p += 1
                next
              elsif bytes[p] == '\r'.ord && p + 1 < to && bytes[p + 1] == '\n'.ord
                io << "\r\n"
                p += 2
                next
              end
              stripped = 0
              while p < to && stripped < indent && (bytes[p] == ' '.ord || bytes[p] == '\t'.ord)
                p += 1
                stripped += 1
              end
              at_line_start = false
            end
            chunk_start = p
            while p < to && bytes[p] != '\n'.ord
              p += 1
            end
            if p < to && bytes[p] == '\n'.ord
              p += 1
              at_line_start = true
            end
            io.write(bytes[chunk_start, p - chunk_start]) if p > chunk_start
          end
        end
        cooked = quoted ? built : unescape(built)
        pieces << cooked unless cooked.empty?
      end

      interps.each do |(i_start, i_end, interp_node)|
        emit_literal.call(pos, i_start)
        pieces << interp_node
        pos = i_end
        at_line_start = false
      end
      emit_literal.call(pos, content_end)
      pieces
    end

    def self.unescape(s : String) : String
      String.build do |io|
        i = 0
        while i < s.size
          c = s[i]
          if c == '\\' && i + 1 < s.size
            n = s[i + 1]
            case n
            when 'a'  then io << '\a'
            when 'b'  then io << '\b'
            when 'f'  then io << '\f'
            when 'n'  then io << '\n'
            when 't'  then io << '\t'
            when 'r'  then io << '\r'
            when 'v'  then io << '\v'
            when '0'  then io << '\0'
            when 'e'  then io << '\e'
            when '\\' then io << '\\'
            when '"'  then io << '"'
            when '\'' then io << '\''
            when '#'  then io << '#'
            when '\n', '\r'
              i += 2
              i += 1 if n == '\r' && i < s.size && s[i] == '\n'
              while i < s.size && (s[i] == ' ' || s[i] == '\t')
                i += 1
              end
              next
            when 'u'
              if i + 2 < s.size && s[i + 2] == '{'
                close = s.index('}', i + 3)
                if close
                  io << s[(i + 3)...close].to_i(16).chr
                  i = close + 1
                  next
                end
              elsif i + 5 < s.size + 1
                io << s[(i + 2)..(i + 5)].to_i(16).chr
                i += 6
                next
              end
              io << 'u'
            else
              io << '\\' << n
            end
            i += 2
          else
            io << c
            i += 1
          end
        end
      end
    end

    def self.char_value(text : String) : Char
      inner = text[1..-2]? || ""
      unescape(inner).each_char.first? || '\0'
    end

    # Cooked name of a `symbol` node: handles `:foo`, `:"foo bar"`, and
    # bare `%i(foo bar)` elements (which carry no leading `:`).
    def self.symbol_value(node : Syntax::Node) : String
      raw = node.text
      unless raw.starts_with?(':')
        return unescape_word_elem(raw)
      end
      text = raw.lchop(':')
      if text.size >= 2 && text.starts_with?('"') && text.ends_with?('"')
        unescape(text[1..-2])
      else
        unescape(text)
      end
    end

    # Key (without the colon or surrounding quotes) and value of a `named_expr` node.
    def self.named_key(node : Syntax::Node) : String
      first = node.named_child(0) || return ""
      first.kind.string_node? ? string_value(first) : first.text
    end

    def self.named_value(node : Syntax::Node) : Syntax::Node
      node.named_child(1) || node.named_child(0).not_nil!
    end

    def named_key(node : Syntax::Node) : String
      self.class.named_key(node)
    end

    def named_value(node : Syntax::Node) : Syntax::Node
      self.class.named_value(node)
    end
  end
end
