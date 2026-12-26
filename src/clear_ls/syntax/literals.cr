require "./node"

module ClearLS::Syntax
  # Cooked values of Crystal string, symbol, and character literal CST nodes.
  module Literals
    # Cooked value of a `string` node (without interpolation): handles `"..."`,
    # `%q(...)`, `%Q(...)`, `%(...)`, and bare `%w(...)` elements.
    def self.string_value(node : Node) : String
      text = node.text
      if text.starts_with?('"')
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

    # Cooked name of a `symbol` node: handles `:foo`, `:"foo bar"`, and
    # bare `%i(foo bar)` elements (which carry no leading `:`).
    def self.symbol_value(node : Node) : String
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

    def self.char_value(text : String) : Char
      inner = text[1..-2]? || ""
      unescape(inner).each_char.first? || '\0'
    end

    # Unescapes `%q(...)` content: only `\\` and escaped delimiter are processed.
    def self.unescape_raw_percent(s : String, open_delim : Char) : String
      return s unless s.includes?('\\')
      close_delim = case open_delim
                    when '(' then ')'
                    when '[' then ']'
                    when '{' then '}'
                    when '<' then '>'
                    else          open_delim
                    end
      String.build(s.bytesize) do |io|
        reader = Char::Reader.new(s)
        while reader.has_next?
          c = reader.current_char
          if c == '\\'
            n = reader.next_char
            unless reader.has_next?
              io << '\\'
              break
            end
            if n == '\\' || n == open_delim || n == close_delim
              io << n
            else
              io << '\\' << n
            end
            reader.next_char
          else
            io << c
            reader.next_char
          end
        end
      end
    end

    # Unescapes bare `%w(...)` / `%i(...)` element escapes (`\ `, `\t`, `\n`,
    # `\\`, and escaped delimiters).
    def self.unescape_word_elem(s : String) : String
      return s unless s.includes?('\\')
      String.build(s.bytesize) do |io|
        reader = Char::Reader.new(s)
        while reader.has_next?
          c = reader.current_char
          if c == '\\'
            n = reader.next_char
            unless reader.has_next?
              io << '\\'
              break
            end
            case n
            when ' ', '\t', '\n', '\r', '\\', '(', ')', '[', ']', '{', '}', '<', '>', '|'
              io << n
            else
              io << '\\' << n
            end
            reader.next_char
          else
            io << c
            reader.next_char
          end
        end
      end
    end

    def self.unescape(s : String) : String
      return s unless s.includes?('\\')
      String.build(s.bytesize) do |io|
        reader = Char::Reader.new(s)
        while reader.has_next?
          c = reader.current_char
          if c == '\\'
            n = reader.next_char
            unless reader.has_next?
              io << '\\'
              break
            end
            case n
            when 'a'  then io << '\a'; reader.next_char
            when 'b'  then io << '\b'; reader.next_char
            when 'f'  then io << '\f'; reader.next_char
            when 'n'  then io << '\n'; reader.next_char
            when 't'  then io << '\t'; reader.next_char
            when 'r'  then io << '\r'; reader.next_char
            when 'v'  then io << '\v'; reader.next_char
            when '0'  then io << '\0'; reader.next_char
            when 'e'  then io << '\e'; reader.next_char
            when '\\' then io << '\\'; reader.next_char
            when '"'  then io << '"'; reader.next_char
            when '\'' then io << '\''; reader.next_char
            when '#'  then io << '#'; reader.next_char
            when '\n', '\r'
              reader.next_char
              reader.next_char if n == '\r' && reader.has_next? && reader.current_char == '\n'
              while reader.has_next? && (reader.current_char == ' ' || reader.current_char == '\t')
                reader.next_char
              end
            when 'u'
              reader.next_char
              if reader.has_next? && reader.current_char == '{'
                start_byte = reader.pos + 1
                if close = s.byte_index('}'.ord.to_u8, start_byte)
                  io << s.byte_slice(start_byte, close - start_byte).to_i(16).chr
                  reader.pos = close + 1
                else
                  io << 'u'
                end
              elsif reader.pos + 4 <= s.bytesize
                io << s.byte_slice(reader.pos, 4).to_i(16).chr
                reader.pos = reader.pos + 4
              else
                io << 'u'
              end
            else
              io << '\\' << n
              reader.next_char
            end
          else
            io << c
            reader.next_char
          end
        end
      end
    end
  end
end
