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
  end
end
