module ClearLS::IDE
  # Formats inlay hint type labels for single-line display.
  module HintFormat
    OPEN_CLOSERS = {'(' => ')', '[' => ']', '{' => '}'}
    CLOSERS      = {')', ']', '}'}

    private enum Kind
      Leaf
      Union
      Nilable
      Metaclass
      Paren
      Call
      Field
    end

    private class Node
      getter kind : Kind
      getter raw : String
      getter name : String
      getter children : Array(Node)

      def initialize(@kind : Kind, @raw : String, @name : String = "", @children : Array(Node) = [] of Node)
      end

      def inner : Node
        @children[0]
      end

      def self.leaf(raw : String) : self
        new(Kind::Leaf, raw)
      end
    end

    # Lightweight parser for `TypeTable#to_s` / `AliasDisplay#render` type strings.
    private struct Parser
      def initialize(@text : String)
        @pos = 0
        @failed = false
      end

      def parse : Node?
        return nil if @text.empty?
        node = parse_union
        return nil if @failed || @pos != @text.bytesize
        node
      end

      private def parse_union : Node
        start = @pos
        first = parse_postfix
        return first if @failed
        return first unless match_bytes?(@pos, " | ")

        parts = [first]
        while !@failed && match_bytes?(@pos, " | ")
          @pos += 3
          parts << parse_postfix
        end
        return first if @failed
        Node.new(Kind::Union, @text.byte_slice(start, @pos - start), children: parts)
      end

      private def parse_postfix : Node
        start = @pos
        node = parse_atom
        return node if @failed

        while @pos < @text.bytesize
          if @text.byte_at(@pos) == '?'.ord
            @pos += 1
            node = Node.new(Kind::Nilable, @text.byte_slice(start, @pos - start), children: [node])
          elsif match_bytes?(@pos, ".class")
            @pos += 6
            node = Node.new(Kind::Metaclass, @text.byte_slice(start, @pos - start), children: [node])
          else
            break
          end
        end
        node
      end

      private def parse_atom : Node
        if @pos >= @text.bytesize
          @failed = true
          return Node.leaf("")
        end

        start = @pos
        b = @text.byte_at(@pos)
        if b == '('.ord
          @pos += 1
          inner = parse_union
          return inner if @failed
          unless @pos < @text.bytesize && @text.byte_at(@pos) == ')'.ord
            @failed = true
            return inner
          end
          @pos += 1
          return Node.new(Kind::Paren, @text.byte_slice(start, @pos - start), children: [inner])
        end

        if b == '?'.ord
          @pos += 1
          return Node.leaf("?")
        end

        while @pos < @text.bytesize
          ch = @text.byte_at(@pos)
          break if ch == '('.ord || ch == ')'.ord || ch == ','.ord || ch == '?'.ord
          break if match_bytes?(@pos, " | ") || match_bytes?(@pos, ".class")
          if ch == '['.ord || ch == ']'.ord || ch == '{'.ord || ch == '}'.ord ||
             ch == '"'.ord || ch == ' '.ord || ch == '\t'.ord || ch == '\n'.ord || ch == '\r'.ord
            @failed = true
            return Node.leaf("")
          end
          @pos += 1
        end

        if @pos == start
          @failed = true
          return Node.leaf("")
        end

        name = @text.byte_slice(start, @pos - start)
        if @pos < @text.bytesize && @text.byte_at(@pos) == '('.ord
          @pos += 1
          args = [] of Node
          if @pos < @text.bytesize && @text.byte_at(@pos) != ')'.ord
            named = name == "NamedTuple"
            loop do
              args << parse_arg(named)
              return Node.leaf("") if @failed
              if match_bytes?(@pos, ", ")
                @pos += 2
              else
                break
              end
            end
          end
          unless @pos < @text.bytesize && @text.byte_at(@pos) == ')'.ord
            @failed = true
            return Node.leaf("")
          end
          @pos += 1
          return Node.new(Kind::Call, @text.byte_slice(start, @pos - start), name: name, children: args)
        end

        Node.leaf(name)
      end

      private def parse_arg(named : Bool) : Node
        start = @pos
        if named && @pos < @text.bytesize
          key_start = @pos
          if @text.byte_at(@pos) == '"'.ord
            @pos += 1
            esc = false
            closed = false
            while @pos < @text.bytesize
              ch = @text.byte_at(@pos)
              @pos += 1
              if esc
                esc = false
              elsif ch == '\\'.ord
                esc = true
              elsif ch == '"'.ord
                closed = true
                break
              end
            end
            unless closed
              @failed = true
              return Node.leaf("")
            end
          else
            while @pos < @text.bytesize
              ch = @text.byte_at(@pos)
              break if ch == ':'.ord || ch == '('.ord || ch == ','.ord || ch == ')'.ord || ch == ' '.ord
              @pos += 1
            end
          end

          if @pos > key_start && match_bytes?(@pos, ": ")
            key = @text.byte_slice(key_start, @pos - key_start)
            @pos += 2
            val = parse_union
            return val if @failed
            return Node.new(Kind::Field, @text.byte_slice(start, @pos - start), name: key, children: [val])
          end
          @pos = start
        end
        parse_union
      end

      private def match_bytes?(pos : Int32, lit : String) : Bool
        return false if pos + lit.bytesize > @text.bytesize
        Slice.new(@text.to_unsafe + pos, lit.bytesize) == lit.to_slice
      end
    end

    # Strips the longest common lexical namespace prefix shared with *scope*
    # from every type path inside *text* (including inside generics, unions,
    # nilables, metaclasses, and named tuples), keeping a shortened name only
    # when `def_map.lookup_path_raw(candidate, scope)` still resolves to the
    # exact same type or alias without being shadowed by a constant or type
    # parameter in scope. Leaves unparseable text or top-level scopes unchanged.
    def self.shorten(text : String, def_map : Semantics::DefMap, scope : Semantics::TypeId) : String
      return text if scope == Semantics::DefMap::PROGRAM || !text.includes?("::")
      scope_name = def_map[scope].full_name
      return text if scope_name.empty?
      node = Parser.new(text).parse || return text
      scope_parts = scope_name.split("::")
      render_shortened(node, def_map, scope, scope_parts)
    end

    private def self.render_shortened(
      node : Node,
      def_map : Semantics::DefMap,
      scope : Semantics::TypeId,
      scope_parts : Array(String),
    ) : String
      case node.kind
      in .leaf?
        shorten_name(node.raw, def_map, scope, scope_parts)
      in .nilable?
        "#{render_shortened(node.inner, def_map, scope, scope_parts)}?"
      in .metaclass?
        "#{render_shortened(node.inner, def_map, scope, scope_parts)}.class"
      in .paren?
        "(#{render_shortened(node.inner, def_map, scope, scope_parts)})"
      in .union?
        node.children.map { |c| render_shortened(c, def_map, scope, scope_parts) }.join(" | ")
      in .field?
        "#{node.name}: #{render_shortened(node.inner, def_map, scope, scope_parts)}"
      in .call?
        head = shorten_name(node.name, def_map, scope, scope_parts)
        args = node.children.map { |c| render_shortened(c, def_map, scope, scope_parts) }.join(", ")
        "#{head}(#{args})"
      end
    end

    private def self.shorten_name(
      name : String,
      def_map : Semantics::DefMap,
      scope : Semantics::TypeId,
      scope_parts : Array(String),
    ) : String
      return name if !name.includes?("::") || name.starts_with?("::")
      parts = name.split("::")
      common = 0
      limit = Math.min(scope_parts.size, parts.size - 1)
      while common < limit && scope_parts[common] == parts[common]
        common += 1
      end
      return name if common == 0
      target = def_map.lookup_path_raw("::" + name) || return name
      common.downto(1) do |k|
        head = parts[k]
        next if shadowed_by_type_param?(head, def_map, scope)
        next if def_map.shadowing_constant_owner(head, scope)
        candidate = parts[k..].join("::")
        return candidate if def_map.lookup_path_raw(candidate, scope) == target
      end
      name
    end

    private def self.shadowed_by_type_param?(name : String, def_map : Semantics::DefMap, scope : Semantics::TypeId) : Bool
      cur = scope.as(Semantics::TypeId?)
      while id = cur
        info = def_map[id]
        return true if info.type_params.includes?(name)
        cur = info.namespace
      end
      false
    end

    # Caps *text* (type text only, excluding `: ` prefix and ellipsis) at
    # *max* characters. Values `<= 0` disable capping.
    #
    # Preserves outer nilable (`?`) and metaclass (`.class`) suffixes on
    # non-union types, cuts cleanly at union (` | `) and container
    # (`NamedTuple`, `Tuple`, `Proc`, multi-arg generics) member boundaries,
    # collapses containers whose first member overflows to `Name(...)`,
    # closes open brackets on hard cuts, and returns *text* unchanged if
    # capping would not shorten it.
    def self.cap(text : String, max : Int32) : String
      return text if max <= 0 || text.size <= max

      out = if node = Parser.new(text).parse
              format(node, max, true)[0]
            else
              hard_cut_balanced(text, max)
            end
      return text if out.nil? || out.size >= text.size
      out
    end

    private def self.format(node : Node, budget : Int32, allow_hard : Bool) : {String?, Bool}
      return {node.raw, true} if node.raw.size <= budget

      case node.kind
      in .nilable?
        inner_s, clean = format(node.inner, budget - 1, allow_hard)
        return {nil, false} unless inner_s
        {"#{inner_s}?", clean}
      in .metaclass?
        if budget > 6
          inner_s, clean = format(node.inner, budget - 6, allow_hard)
          if inner_s && inner_s.ends_with?(')')
            return {"#{inner_s}.class", clean}
          end
        end
        return {nil, false} unless allow_hard
        {hard_cut_balanced(node.raw, budget), false}
      in .paren?
        inner_s, clean = format(node.inner, budget - 1, allow_hard)
        return {nil, false} unless inner_s
        {"(#{inner_s})", clean}
      in .union?
        format_union(node, budget, allow_hard)
      in .field?
        rem = budget - node.name.size - 2
        return {nil, false} if rem <= 0
        val_s, clean = format(node.inner, rem, false)
        return {nil, false} unless val_s && clean
        {"#{node.name}: #{val_s}", true}
      in .call?
        format_call(node, budget, allow_hard)
      in .leaf?
        return {nil, false} unless allow_hard
        {hard_cut_balanced(node.raw, budget), false}
      end
    end

    private def self.format_union(node : Node, budget : Int32, allow_hard : Bool) : {String?, Bool}
      members = node.children
      if members[0].raw.size <= budget
        used = members[0].raw.size
        i = 0
        while i + 1 < members.size && used + 3 + members[i + 1].raw.size <= budget
          used += 3 + members[i + 1].raw.size
          i += 1
        end
        return {node.raw, true} if i == members.size - 1
        prefix = String.build do |io|
          (0..i).each do |idx|
            io << " | " if idx > 0
            io << members[idx].raw
          end
          io << " | ..."
        end
        return {prefix, true}
      end

      first_s, clean = format(members[0], budget - 6, false)
      if first_s && clean && !first_s.ends_with?("...")
        return {"#{first_s} | ...", true}
      end

      return {nil, false} unless allow_hard
      {hard_cut_balanced(node.raw, budget), false}
    end

    private def self.format_call(node : Node, budget : Int32, allow_hard : Bool) : {String?, Bool}
      name = node.name
      args = node.children
      rem = budget - name.size - 1
      multi = name == "NamedTuple" || name == "Tuple" || name == "Proc" || args.size != 1

      if rem <= 0
        return {"#{name}(...)", true} if name.size <= budget
        return {nil, false} unless allow_hard
        return {hard_cut_balanced(node.raw, budget), false}
      end

      unless multi
        inner_s, clean = format(args[0], rem, allow_hard)
        if inner_s.nil?
          return {"#{name}(...)", true} if name.size <= budget
          return {nil, false}
        end
        return {"#{name}(#{inner_s})", clean}
      end

      return {node.raw, true} if args.empty?

      if args.size == 1
        inner_s, clean = format(args[0], rem, false)
        return {"#{name}(#{inner_s})", true} if inner_s && clean
        return {"#{name}(...)", true}
      end

      if args[0].raw.size <= rem
        used = args[0].raw.size
        i = 0
        while i + 1 < args.size && used + 2 + args[i + 1].raw.size <= rem
          used += 2 + args[i + 1].raw.size
          i += 1
        end
        return {node.raw, true} if i == args.size - 1

        kept = String.build do |io|
          (0..i).each do |idx|
            io << ", " if idx > 0
            io << args[idx].raw
          end
        end

        if i + 1 == args.size - 1
          last_rem = rem - used - 2
          if last_rem > 0
            last_s, clean = format(args.last, last_rem, false)
            if last_s && clean
              return {"#{name}(#{kept}, #{last_s})", true}
            end
          end
        end

        return {"#{name}(#{kept}, ...)", true}
      end

      {"#{name}(...)", true}
    end

    private def self.hard_cut_balanced(text : String, max : Int32) : String
      return "..." if max <= 0

      brackets = [] of Char
      in_string = false
      escaped = false
      hard_pos = text.bytesize
      hard_brackets = [] of Char

      reader = Char::Reader.new(text)
      char_idx = 0
      while reader.has_next?
        pos = reader.pos
        c = reader.current_char

        if char_idx == max
          hard_pos = pos
          hard_brackets = brackets.dup
          break
        end

        if in_string
          if escaped
            escaped = false
          elsif c == '\\'
            escaped = true
          elsif c == '"'
            in_string = false
          end
        elsif c == '"'
          in_string = true
        elsif closer = OPEN_CLOSERS[c]?
          brackets << closer
        elsif CLOSERS.includes?(c)
          brackets.pop? if brackets.last? == c
        end

        char_idx += 1
        reader.next_char
      end

      prefix = text.byte_slice(0, hard_pos)
      String.build(prefix.bytesize + 3 + hard_brackets.size) do |io|
        io << prefix << "..."
        hard_brackets.reverse_each { |c| io << c }
      end
    end
  end
end
