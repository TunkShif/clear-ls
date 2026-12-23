module ClearLS::Syntax
  # Zero-allocation byte-level Crystal lexical scanner for contexts where a
  # full Tree-sitter CST is unavailable, incomplete (cursor lookahead),
  # opaque (`macro_content`, compiler fact bodies), or intentionally bounded
  # (truncated multi-kilobyte constant literals).
  module Scan
    # Skips a double-quoted string (or command `` `...` ``) starting at
    # *quote_byte*, handling escapes and nested `#{...}` interpolations.
    # Returns the byte offset immediately after the closing quote, or `nil`
    # when unterminated before *limit*.
    def self.skip_double_quoted(
      bytes : Bytes,
      quote_byte : Int32,
      limit : Int32 = bytes.size,
      *,
      quote : UInt8 = '"'.ord.to_u8,
    ) : Int32?
      i = quote_byte + 1
      while i < limit
        b = bytes[i]
        if b == '\\'.ord
          i += 2
          next
        elsif b == '#'.ord && i + 1 < limit && bytes[i + 1] == '{'.ord
          i = skip_interpolation(bytes, i + 1, limit) || return nil
          next
        elsif b == quote
          return i + 1
        end
        i += 1
      end
      nil
    end

    # Skips a Crystal char literal `'...'` starting at *quote_byte*.
    # Returns the byte offset immediately after the closing quote, or `nil`
    # when empty or unterminated before *limit*.
    def self.skip_char_literal(bytes : Bytes, quote_byte : Int32, limit : Int32 = bytes.size) : Int32?
      i = quote_byte + 1
      return nil if i >= limit || bytes[i] == '\''.ord
      while i < limit
        b = bytes[i]
        if b == '\\'.ord
          i += 2
          next
        elsif b == '\''.ord
          return i + 1
        end
        i += 1
      end
      nil
    end

    # Skips a `# ...` line comment starting at *hash_byte*.
    # Returns the byte offset immediately after `\n`, or *limit* if the
    # comment runs to the end of the slice.
    def self.skip_line_comment(bytes : Bytes, hash_byte : Int32, limit : Int32 = bytes.size) : Int32
      i = hash_byte + 1
      while i < limit
        return i + 1 if bytes[i] == '\n'.ord
        i += 1
      end
      limit
    end

    def self.percent_close_delimiter(open_b : UInt8, *, allow_pipe : Bool = true) : UInt8?
      case open_b
      when '('.ord then ')'.ord.to_u8
      when '['.ord then ']'.ord.to_u8
      when '{'.ord then '}'.ord.to_u8
      when '<'.ord then '>'.ord.to_u8
      when '|'.ord then allow_pipe ? '|'.ord.to_u8 : nil
      else              nil
      end
    end

    # Skips a `%`-literal (`%(...)`, `%q(...)`, `%Q(...)`, `%r(...)`, `%w(...)`,
    # `%i(...)`, `%x(...)`) starting at *percent_byte*.
    # When *string_only* is true, only string forms (`%`, `%q`, `%Q`) match.
    # Returns the byte offset immediately after the closing delimiter, or `nil`
    # when not a percent literal or unterminated before *limit*.
    def self.skip_percent_literal(
      bytes : Bytes,
      percent_byte : Int32,
      limit : Int32 = bytes.size,
      *,
      allow_pipe : Bool = true,
      string_only : Bool = false,
    ) : Int32?
      return nil if percent_byte + 1 >= limit
      # Modulo operator (`a%(b)`), not a percent literal.
      return nil if percent_byte > 0 && value_end_byte?(bytes[percent_byte - 1])

      b1 = bytes[percent_byte + 1]
      interpolate = true
      open_idx = percent_byte + 1
      open_b = b1

      if b1 == 'q'.ord || b1 == 'Q'.ord || (!string_only && (b1 == 'r'.ord || b1 == 'w'.ord || b1 == 'i'.ord || b1 == 'x'.ord))
        return nil if percent_byte + 2 >= limit
        open_idx = percent_byte + 2
        open_b = bytes[open_idx]
        interpolate = b1 == 'Q'.ord || b1 == 'r'.ord || b1 == 'x'.ord
      end

      close_b = percent_close_delimiter(open_b, allow_pipe: allow_pipe) || return nil
      nest = 1
      i = open_idx + 1
      while i < limit
        b = bytes[i]
        if b == '\\'.ord
          i += 2
          next
        elsif interpolate && b == '#'.ord && i + 1 < limit && bytes[i + 1] == '{'.ord
          i = skip_interpolation(bytes, i + 1, limit) || return nil
          next
        elsif open_b != close_b && b == open_b
          nest += 1
        elsif b == close_b
          nest -= 1
          return i + 1 if nest == 0
        end
        i += 1
      end
      nil
    end

    # Heuristic for whether `/` at *slash_byte* begins a regex literal rather
    # than division, given the previous non-whitespace byte.
    def self.regex_start?(bytes : Bytes, slash_byte : Int32, prev_non_ws : UInt8?, limit : Int32 = bytes.size) : Bool
      return false unless slash_byte + 1 < limit
      nxt = bytes[slash_byte + 1]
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

    # Skips a `/.../` regex literal starting at *slash_byte*, handling escapes,
    # character classes `[...]`, and `#{...}` interpolations.
    # Returns the byte offset immediately after the closing `/`, or `nil` when
    # unterminated before *limit*.
    def self.skip_regex_literal(bytes : Bytes, slash_byte : Int32, limit : Int32 = bytes.size) : Int32?
      i = slash_byte + 1
      in_class = false
      while i < limit
        b = bytes[i]
        if b == '\\'.ord
          i += 2
          next
        elsif !in_class && b == '#'.ord && i + 1 < limit && bytes[i + 1] == '{'.ord
          i = skip_interpolation(bytes, i + 1, limit) || return nil
          next
        elsif b == '['.ord
          in_class = true
        elsif b == ']'.ord && in_class
          in_class = false
        elsif b == '/'.ord && !in_class
          return i + 1
        end
        i += 1
      end
      nil
    end

    # Skips a `#{...}` interpolation starting at *open_brace* (`{`).
    # Returns the byte offset immediately after the matching `}`, or `nil` when
    # unterminated before *limit*.
    def self.skip_interpolation(bytes : Bytes, open_brace : Int32, limit : Int32 = bytes.size) : Int32?
      depth = 1
      i = open_brace + 1
      prev_non_ws : UInt8? = nil
      while i < limit
        b = bytes[i]
        if stepped = skip_literal_or_comment(bytes, i, limit, prev_non_ws)
          next_i, prev_non_ws = stepped
          return nil if next_i.nil?
          i = next_i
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
      nil
    end

    # Finds the matching `}}` (*expr*: true) or `%}` (*expr*: false) starting
    # at *from* (immediately after `{{` or `{%`), tracking `{}` nesting while
    # skipping Crystal literals and `#` comments.
    # Returns `{inner_end_byte, after_close_byte}`, or `nil` if unterminated.
    def self.find_macro_tag_close(
      bytes : Bytes,
      from : Int32,
      expr : Bool,
      limit : Int32 = bytes.size,
    ) : {Int32, Int32}?
      depth = 0
      i = from
      prev_non_ws : UInt8? = nil
      while i < limit
        b = bytes[i]
        if !expr && depth == 0 && b == '%'.ord && i + 1 < limit && bytes[i + 1] == '}'.ord
          return {i, i + 2}
        end
        if stepped = skip_literal_or_comment(bytes, i, limit, prev_non_ws)
          next_i, prev_non_ws = stepped
          return nil if next_i.nil?
          i = next_i
          next
        elsif b == '{'.ord
          depth += 1
        elsif b == '}'.ord
          if depth == 0
            return {i, i + 2} if expr && i + 1 < limit && bytes[i + 1] == '}'.ord
          else
            depth -= 1
          end
        end
        prev_non_ws = b unless b == ' '.ord || b == '\t'.ord || b == '\r'.ord
        i += 1
      end
      nil
    end

    # Byte index of the matching *close_b* for *open_b* at *open_byte*,
    # skipping Crystal strings, char literals, comments, percent literals,
    # and regexes.
    def self.matching_delimiter(text : String, open_byte : Int32, open_b : UInt8, close_b : UInt8) : Int32?
      bytes = text.to_slice
      limit = bytes.size
      i = open_byte + 1
      depth = 1
      prev_non_ws : UInt8? = open_b
      while i < limit
        b = bytes[i]
        if stepped = skip_literal_or_comment(bytes, i, limit, prev_non_ws)
          next_i, prev_non_ws = stepped
          return nil if next_i.nil?
          i = next_i
          next
        elsif b == open_b
          depth += 1
        elsif b == close_b
          depth -= 1
          return i if depth == 0
        end
        prev_non_ws = b unless b == ' '.ord || b == '\t'.ord || b == '\r'.ord
        i += 1
      end
      nil
    end

    # True when *text* contains *keyword* as a standalone Crystal keyword
    # token outside string/char/percent/regex literals, `#` comments, symbols
    # (`:kw`), member calls (`.kw`), ivars (`@kw`), and named keys (`kw:`).
    def self.contains_keyword?(text : String, keyword : String) : Bool
      bytes = text.to_slice
      limit = bytes.size
      kw = keyword.to_slice
      kw_len = kw.size
      return false if kw_len == 0 || kw_len > limit

      i = 0
      prev_non_ws : UInt8? = nil
      while i < limit
        b = bytes[i]
        if stepped = skip_literal_or_comment(bytes, i, limit, prev_non_ws)
          next_i, prev_non_ws = stepped
          return false if next_i.nil?
          i = next_i
          next
        elsif b == ':'.ord && i + 1 < limit && bytes[i + 1] == '"'.ord
          i = skip_double_quoted(bytes, i + 1, limit) || return false
          prev_non_ws = '"'.ord.to_u8
          next
        elsif ident_start_byte?(b)
          start = i
          i += 1
          while i < limit && ident_continue_byte?(bytes[i])
            i += 1
          end
          if i - start == kw_len && bytes[start, kw_len] == kw
            prev_b = start > 0 ? bytes[start - 1] : nil
            next_b = i < limit ? bytes[i] : nil
            preceded_by_qualifier = prev_b == '.'.ord || prev_b == ':'.ord || prev_b == '@'.ord
            followed_by_suffix = next_b == '?'.ord || next_b == '!'.ord || next_b == ':'.ord
            return true unless preceded_by_qualifier || followed_by_suffix
          end
          prev_non_ws = bytes[i - 1]
          next
        end
        prev_non_ws = b unless b == ' '.ord || b == '\t'.ord || b == '\r'.ord
        i += 1
      end
      false
    end

    # Truncates a large collection or call literal (`[...]`, `{...}`,
    # `Slice(T).literal(1, 2, ...)`, `%w(...)`, `%i(...)`) after a complete
    # top-level entry within *max_bytes* (extending up to *hard_limit* if the
    # first entry exceeds *max_bytes*), closing the single outer delimiter.
    # Returns `nil` when no safe truncation point exists.
    def self.truncate_collection_prefix(
      text : String,
      *,
      max_bytes : Int32 = 1024,
      hard_limit : Int32 = 4096,
    ) : String?
      bytes = text.to_slice
      limit = Math.min(bytes.size, hard_limit)
      return nil if limit == 0

      # `%w(...)` / `%i(...)` word/symbol arrays have whitespace-separated entries.
      start = 0
      while start < limit && whitespace_byte?(bytes[start])
        start += 1
      end
      if start + 2 < limit && bytes[start] == '%'.ord && (bytes[start + 1] == 'w'.ord || bytes[start + 1] == 'i'.ord)
        if close_b = percent_close_delimiter(bytes[start + 2])
          return truncate_word_array(bytes, start, close_b, Math.min(limit, start + max_bytes), limit)
        end
      end

      opens = [] of UInt8
      last_cut = nil.as(Int32?)
      outer_open = nil.as(UInt8?)
      prev_non_ws : UInt8? = nil
      i = start
      soft_end = Math.min(limit, start + max_bytes)

      while i < limit
        break if i >= soft_end && !last_cut.nil?
        b = bytes[i]
        if stepped = skip_literal_or_comment(bytes, i, limit, prev_non_ws)
          next_i, prev_non_ws = stepped
          break if next_i.nil?
          i = next_i
          next
        end
        case b
        when '('.ord, '['.ord, '{'.ord
          opens << b
        when ')'.ord, ']'.ord, '}'.ord
          expected = opens.last?.try { |o| closing_bracket_for(o) }
          return nil unless expected == b
          opens.pop
          if opens.empty?
            # Closed a preceding delimiter group (e.g. `Hash(String, Int32)`
            # before `{...}`): earlier commas are not inside the outer value.
            last_cut = nil
            outer_open = nil
          end
        when ','.ord
          if opens.size == 1
            last_cut = i
            outer_open = opens[0]
          end
        end
        prev_non_ws = b unless b == ' '.ord || b == '\t'.ord || b == '\r'.ord
        i += 1
      end

      cut = last_cut || return nil
      open_b = outer_open || return nil
      close_b = closing_bracket_for(open_b) || return nil
      String.build(cut - start + 1) do |io|
        io.write(bytes[start, cut - start])
        io.write_byte(close_b)
      end
    end

    # Attempts to skip a Crystal string, char, `#` comment, `%` literal, or
    # regex literal at *i*. Returns `nil` when *i* does not start one of those;
    # otherwise returns `{next_index_or_nil, updated_prev_non_ws}` where a `nil`
    # next index signals an unterminated literal before *limit*.
    private def self.skip_literal_or_comment(
      bytes : Bytes,
      i : Int32,
      limit : Int32,
      prev_non_ws : UInt8?,
    ) : {Int32?, UInt8?}?
      b = bytes[i]
      case b
      when '"'.ord
        {skip_double_quoted(bytes, i, limit), '"'.ord.to_u8}
      when '\''.ord
        {skip_char_literal(bytes, i, limit), '\''.ord.to_u8}
      when '#'.ord
        {skip_line_comment(bytes, i, limit), '\n'.ord.to_u8}
      when '%'.ord
        if percent_literal_start?(bytes, i, limit)
          {skip_percent_literal(bytes, i, limit), '"'.ord.to_u8}
        end
      when '/'.ord
        if regex_start?(bytes, i, prev_non_ws, limit)
          {skip_regex_literal(bytes, i, limit), '/'.ord.to_u8}
        end
      else
        nil
      end
    end

    private def self.percent_literal_start?(bytes : Bytes, i : Int32, limit : Int32) : Bool
      return false if i + 1 >= limit
      return false if i > 0 && value_end_byte?(bytes[i - 1])
      b1 = bytes[i + 1]
      if b1 == 'q'.ord || b1 == 'Q'.ord || b1 == 'r'.ord || b1 == 'w'.ord || b1 == 'i'.ord || b1 == 'x'.ord
        i + 2 < limit && !percent_close_delimiter(bytes[i + 2]).nil?
      else
        !percent_close_delimiter(b1).nil?
      end
    end

    private def self.truncate_word_array(
      bytes : Bytes,
      start : Int32,
      close_b : UInt8,
      soft_end : Int32,
      limit : Int32,
    ) : String?
      open_b = bytes[start + 2]
      i = start + 3
      nest = 1
      has_word = false
      last_cut = nil.as(Int32?)
      while i < limit
        break if i >= soft_end && !last_cut.nil?
        b = bytes[i]
        if b == '\\'.ord
          has_word = true
          i += 2
          next
        elsif open_b != close_b && b == open_b
          nest += 1
          has_word = true
        elsif b == close_b
          nest -= 1
          return String.new(bytes[start, i + 1 - start]) if nest == 0
          has_word = true
        elsif nest == 1 && whitespace_byte?(b)
          last_cut = i if has_word
        else
          has_word = true
        end
        i += 1
      end
      cut = last_cut || return nil
      String.build(cut - start + 1) do |io|
        io.write(bytes[start, cut - start])
        io.write_byte(close_b)
      end
    end

    # Byte offset of the start of the line containing *offset*.
    def self.line_start(bytes : Bytes, offset : UInt32) : UInt32
      i = offset
      while i > 0 && bytes[i - 1] != '\n'.ord
        i -= 1
      end
      i
    end

    def self.line_start(text : String, offset : UInt32) : UInt32
      line_start(text.to_slice, offset)
    end

    private def self.closing_bracket_for(open_b : UInt8) : UInt8?
      case open_b
      when '('.ord then ')'.ord.to_u8
      when '['.ord then ']'.ord.to_u8
      when '{'.ord then '}'.ord.to_u8
      else              nil
      end
    end

    private def self.value_end_byte?(b : UInt8) : Bool
      ident_continue_byte?(b) || b == ')'.ord || b == ']'.ord || b == '?'.ord || b == '!'.ord
    end

    private def self.ident_start_byte?(b : UInt8) : Bool
      (b >= 'a'.ord && b <= 'z'.ord) || (b >= 'A'.ord && b <= 'Z'.ord) || b == '_'.ord
    end

    private def self.ident_continue_byte?(b : UInt8) : Bool
      ident_start_byte?(b) || (b >= '0'.ord && b <= '9'.ord)
    end

    private def self.whitespace_byte?(b : UInt8) : Bool
      b == ' '.ord || b == '\t'.ord || b == '\n'.ord || b == '\r'.ord
    end
  end
end
