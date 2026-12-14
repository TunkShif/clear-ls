module ClearLS::IDE
  # Formats inlay hint type labels for single-line display.
  module HintFormat
    OPEN_CLOSERS = {'(' => ')', '[' => ']', '{' => '}'}
    CLOSERS      = {')', ']', '}'}

    # Caps *text* (type text only, excluding `: ` prefix and ellipsis) at
    # *max* characters. Values `<= 0` disable capping.
    #
    # Cuts at the last `" | "` member boundary whose prefix fits within
    # *max* characters, appends `" | ..."` (or hard-cuts at *max* and
    # appends `"..."` when no union boundary fits), and closes any
    # brackets left open before the cut.
    def self.cap(text : String, max : Int32) : String
      return text if max <= 0 || text.size <= max

      brackets = [] of Char
      in_string = false
      escaped = false
      last_union : Int32? = nil
      union_brackets = [] of Char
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
        end

        if !in_string && char_idx > 0 && char_idx <= max && pos + 3 <= text.bytesize && text.byte_slice(pos, 3) == " | "
          last_union = pos
          union_brackets = brackets.dup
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

      if cut = last_union
        append_ellipsis(text.byte_slice(0, cut), " | ...", union_brackets)
      else
        append_ellipsis(text.byte_slice(0, hard_pos), "...", hard_brackets)
      end
    end

    private def self.append_ellipsis(prefix : String, ellipsis : String, open_brackets : Array(Char)) : String
      String.build(prefix.bytesize + ellipsis.bytesize + open_brackets.size) do |io|
        io << prefix << ellipsis
        open_brackets.reverse_each { |c| io << c }
      end
    end
  end
end
