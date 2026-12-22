require "../syntax"
require "../vfs"

module ClearLS::IDE
  # Parses a patched copy of an open file, restricting Tree-sitter to the
  # enclosing `method_def` via `parse_ranges` when the cursor and edit sit
  # cleanly inside one (~0.1-0.2 ms against 10-22 ms for a full parse of a
  # multi-thousand-line file). Byte coordinates stay in the full file's
  # space, so `Bodies`, `Typing`, and cursor lookups work unchanged.
  module PatchedParse
    # An errored `method_def` spanning more than this and over half the file
    # indicates an unclosed block (e.g. `if`) swallowed the rest of the file;
    # fall back to a single full-file parse so callers like `StatementSite`
    # can reuse it directly.
    RUNAWAY_DEF_BYTES = 32_768

    # Byte range of the `method_def` enclosing *at* in *tree*, or nil when
    # *at* is outside a def (file-level or type-body code: its bindings come
    # from the whole tree, so it needs a full parse).
    def self.enclosing_def_range(tree : Syntax::Tree, at : UInt32) : TextRange?
      node = tree.node_at(at, at)
      while n = node
        if n.kind.method_def?
          r = n.range
          if n.has_error? && r.size > RUNAWAY_DEF_BYTES && r.size.to_i64 * 2 > tree.text.bytesize.to_i64
            return nil
          end
          return r
        end
        node = n.parent
      end
      nil
    end

    # Parses *patched* (produced by editing *state*'s text) using a pooled
    # parser. Returns `{tree, scoped_range}`, where *scoped_range* is the
    # original enclosing `method_def` range when range-scoped parsing was
    # used, or `nil` for a full-file parse. Caller owns and must dispose
    # the returned `Syntax::Tree`.
    def self.parse(
      state : FileState,
      patched : String,
      anchor : UInt32,
      edit_start : UInt32 = anchor,
      edit_end : UInt32 = anchor,
    ) : {Syntax::Tree, TextRange?}
      if r = enclosing_def_range(state.tree, anchor)
        if edit_start >= r.start && edit_end <= r.end
          delta = patched.bytesize.to_i64 - state.text.bytesize.to_i64
          stop = r.end.to_i64 + delta
          if stop > r.start.to_i64 && stop <= patched.bytesize
            tree = Syntax::Parser.parse_ranges(patched, [TextRange.new(r.start, stop.to_u32)], LineIndex.new(patched))
            return {tree, r}
          end
        end
      end
      {Syntax::Parser.parse(patched), nil}
    end

    # Like `.parse`, yielding `{tree, scoped_range}` and disposing `tree`
    # deterministically on scope exit.
    def self.with_tree(
      state : FileState,
      patched : String,
      anchor : UInt32,
      edit_start : UInt32 = anchor,
      edit_end : UInt32 = anchor,
      &
    )
      tree, scoped = parse(state, patched, anchor, edit_start, edit_end)
      begin
        yield tree, scoped
      ensure
        tree.dispose
      end
    end
  end
end
