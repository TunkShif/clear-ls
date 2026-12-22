require "weak_ref"
require "./node"

module ClearLS::Syntax
  # A text replacement in byte offsets of the old text.
  record TextEdit, range : TextRange, new_text : String do
    def self.insert(offset : UInt32, text : String) : self
      new(TextRange.empty(offset), text)
    end

    def self.delete(range : TextRange) : self
      new(range, "")
    end

    def apply(text : String) : String
      bytes = text.to_slice
      String.build(text.bytesize - range.size + new_text.bytesize) do |io|
        io.write(bytes[0, range.start])
        io << new_text
        io.write(bytes[range.end..])
      end
    end
  end

  # The body of one branch of a `{% if/unless/elsif/else %}` chain: the
  # `then` field, or a `{% else %}`'s `body`.
  def self.branch_body?(node : Node) : Bool
    return false unless node.kind.expressions?
    owner = node.parent || return false
    case owner.kind
    when .macro_if?, .macro_unless?, .macro_elsif? then owner.field(Field::Then) == node
    when .macro_else?                              then owner.field(Field::Body) == node
    else                                                false
    end
  end

  # True when *line* ends with a line-continuation backslash (outside comments).
  private def self.line_continues?(tree : Tree, line : UInt32) : Bool
    r = tree.line_index.line_range(line)
    stop = r.end
    bytes = tree.text.to_slice
    stop -= 1 if stop > r.start && bytes[stop - 1] == '\r'.ord
    return false unless stop > r.start && bytes[stop - 1] == '\\'.ord
    !tree.root.descendant(stop - 1, stop - 1, named: true).try(&.kind.comment?)
  end

  # Matches a `heredoc_start` node (`<<-END` / `<<-'END'`) to its
  # sibling `heredoc_body` in Crystal's FIFO per-line order (including
  # logical lines joined by `\` line continuations).
  def self.heredoc_body_for(hs : Node) : Node?
    return nil unless hs.kind.heredoc_start?
    tree = hs.tree
    index = tree.line_index
    hs_line = hs.lines[0]
    first_line = hs_line
    while first_line > 0 && line_continues?(tree, first_line - 1)
      first_line -= 1
    end
    last_line = hs_line
    while last_line + 1 < index.line_count && line_continues?(tree, last_line)
      last_line += 1
    end
    logical_start = index.line_range(first_line).start
    logical_end = index.line_range(last_line).end

    k = 0
    tree.root.walk do |n|
      next false if n.end_byte <= logical_start || n.start_byte >= logical_end
      next false if n.kind.heredoc_body? && !n.range.covers?(hs.range)
      k += 1 if n.kind.heredoc_start? && n.start_byte < hs.start_byte
      true
    end

    expected_line = last_line + 1
    seen = 0
    found : Node? = nil
    tree.root.walk do |n|
      next false if found
      next false if n.end_byte <= logical_end
      if n.kind.heredoc_body? && n.start_byte > logical_end
        if n.lines[0] == expected_line
          if seen == k
            found = n
          else
            seen += 1
            expected_line = n.lines[1] + 1
          end
        end
        next false
      end
      true
    end
    found
  end

  # An immutable parse of one text revision.
  #
  # Owns the native tree, its source text, and the line index used to
  # compute Tree-sitter points. Never mutated after construction (but for
  # the `#macro_branch` cache, which is locked); edits make a new `Tree`
  # (`Parser#reparse`). Sharing across fibers is safe for reads; use
  # `#copy` before handing the tree to another thread.
  class Tree
    @@live_trees = Atomic(Int64).new(0_i64)

    def self.live_count : Int64
      @@live_trees.get
    end

    getter text : String
    getter line_index : LineIndex
    # Byte ranges (in this text) whose structure changed relative to the tree
    # this one was reparsed from; `nil` for a fresh parse.
    getter changed_ranges : Array(TextRange)?
    @raw : LibTreeSitter::TSTree*
    # For a `#macro_branch` tree: the branch body in the outer tree. Weak:
    # the outer tree holds its branch trees, and a cycle of finalizable
    # objects is never collected.
    @host_raw : LibTreeSitter::TSNode? = nil
    @host_tree : WeakRef(Tree)? = nil
    @branches : Hash(UInt32, Tree)? = nil
    @branch_lock = Mutex.new
    @disposed = false

    protected def initialize(@raw, @text, @line_index, @changed_ranges = nil)
      @@live_trees.add(1)
    end

    # Explicitly frees the native Tree-sitter tree (and any cached
    # `#macro_branch` trees) without waiting for GC finalization. Only call
    # on a strictly-owned transient `Tree` with no escaping `Node`s.
    def dispose : Nil
      return if @disposed
      @disposed = true
      @@live_trees.sub(1)
      if branches = @branches
        @branches = nil
        branches.each_value(&.dispose)
      end
      LibTreeSitter.ts_tree_delete(@raw)
      @raw = Pointer(LibTreeSitter::TSTree).null
    end

    def finalize
      return if @disposed
      @disposed = true
      @@live_trees.sub(1)
      LibTreeSitter.ts_tree_delete(@raw)
    end

    def to_unsafe : LibTreeSitter::TSTree*
      @raw
    end

    def root : Node
      Node.new(LibTreeSitter.ts_tree_root_node(@raw), self)
    end

    def has_error? : Bool
      root.has_error?
    end

    # Smallest node spanning `[start, stop)`, like `root.descendant`, but
    # inside a plain `{% if %}` branch (`#macro_branch`) the node comes from
    # the branch's own parse, so features see code instead of one
    # `macro_content`.
    def node_at(start : UInt32, stop : UInt32 = start, *, named : Bool = false) : Node?
      node = root.descendant(start, stop, named: named) || return nil
      return node unless node.kind.macro_content? && start >= node.start_byte && stop <= node.end_byte
      body = node.parent || return node
      branch = macro_branch(body) || return node
      branch.node_at(start, stop, named: named) || node
    end

    # Pre-order walk like `root.walk` (return `false` from the block to
    # skip a node's children), that walks each plain `{% if %}` branch in
    # its own parse (`#macro_branch`) instead of its `macro_content`. A
    # branch's text has no macro nodes, so branches don't nest.
    def walk_code(& : Node -> Bool?) : Nil
      root.walk do |n|
        next false if (yield n) == false
        next true unless n.kind.expressions? && (branch = macro_branch(n))
        branch.root.walk { |m| yield m }
        false
      end
    end

    # A plain branch of a `{% if/unless/elsif/else %}`, parsed as code
    # once and kept: *body* is the branch body (`then` or `else` body)
    # and holds only `macro_content`. Nil for other nodes and for branches
    # with `{{ }}`, `{% for %}` or `{% %}` inside (their text is not the
    # code the compiler sees).
    def macro_branch(body : Node) : Tree?
      # Cheap tests first: `branch_body?` walks to the parent.
      return nil unless body.kind.expressions? && body.named_child(0).try(&.kind.macro_content?)
      return nil unless Syntax.branch_body?(body)
      parts = body.named_children
      return nil if parts.empty? || !parts.all?(&.kind.macro_content?)
      @branch_lock.synchronize do
        branches = @branches ||= {} of UInt32 => Tree
        branches[body.start_byte] ||= begin
          t = Parser.parse_ranges(@text, parts.map(&.range), @line_index)
          t.host = body
          t
        end
      end
    end

    # For a `#macro_branch` tree: the branch body in the outer tree (nil
    # once that tree is gone). The root's `Node#parent` is this node, so
    # parent walks leave the branch.
    def host : Node?
      raw = @host_raw || return nil
      tree = @host_tree.try(&.value) || return nil
      Node.new(raw, tree)
    end

    protected def host=(node : Node) : Nil
      @host_raw = node.raw
      @host_tree = WeakRef.new(node.tree)
    end

    # Cheap reference-counted copy, for use on another thread. Branch
    # trees are not copied (they are parsed again on use).
    def copy : Tree
      Tree.new(LibTreeSitter.ts_tree_copy(@raw), @text, @line_index)
    ensure
      Syntax.keep_alive(self)
    end

    # Tree-sitter requires the *edited* old tree here, so this is only called
    # from `Parser#reparse`.
    protected def compute_changed_ranges(edited_old : Tree) : Nil
      ptr = LibTreeSitter.ts_tree_get_changed_ranges(edited_old, @raw, out count)
      @changed_ranges = Array(TextRange).new(count) { |i| TextRange.new(ptr[i].start_byte, ptr[i].end_byte) }
    ensure
      Syntax.free_native(ptr.as(Void*)) if ptr
      Syntax.keep_alive(edited_old)
    end
  end

  # Wraps a `TSParser`. Not thread-safe; use one parser per thread or check
  # one out via `.borrow` / `.parse` / `.with_tree`.
  class Parser
    MAX_POOL = 16

    @@live_parsers = Atomic(Int64).new(0_i64)
    @@pool = [] of Parser
    @@pool_lock = Mutex.new

    def self.live_count : Int64
      @@live_parsers.get
    end

    def self.pool_size : Int32
      @@pool_lock.synchronize { @@pool.size }
    end

    # Checks out a reusable `Parser` from the process-wide pool, yields it,
    # and returns it (or disposes it if the pool is full). Thread-safe and
    # re-entrancy-safe: concurrent or nested borrows receive distinct parsers.
    def self.borrow(&)
      parser = @@pool_lock.synchronize { @@pool.pop? } || new
      begin
        yield parser
      ensure
        unless parser.disposed?
          dispose_excess = false
          @@pool_lock.synchronize do
            if @@pool.size < MAX_POOL
              @@pool << parser
            else
              dispose_excess = true
            end
          end
          parser.dispose if dispose_excess
        end
      end
    end

    # Parses *text* using a pooled parser; the caller owns the returned `Tree`.
    def self.parse(text : String) : Tree
      borrow(&.parse(text))
    end

    # Parses *ranges* of *text* using a pooled parser; the caller owns the returned `Tree`.
    def self.parse_ranges(text : String, ranges : Array(TextRange), line_index : LineIndex = LineIndex.new(text)) : Tree
      borrow(&.parse_ranges(text, ranges, line_index))
    end

    # Parses *text* using a pooled parser, yields the transient `Tree`, and
    # deterministically disposes it on scope exit. The parser is returned to
    # the pool before yielding, so nested borrows inside the block reuse it.
    def self.with_tree(text : String, &)
      tree = parse(text)
      begin
        yield tree
      ensure
        tree.dispose
      end
    end

    # Like `.with_tree`, for `parse_ranges`.
    def self.with_ranges(text : String, ranges : Array(TextRange), line_index : LineIndex = LineIndex.new(text), &)
      tree = parse_ranges(text, ranges, line_index)
      begin
        yield tree
      ensure
        tree.dispose
      end
    end

    @raw : LibTreeSitter::TSParser*
    @disposed = false

    def initialize
      @raw = LibTreeSitter.ts_parser_new
      unless LibTreeSitter.ts_parser_set_language(@raw, Grammar.language)
        LibTreeSitter.ts_parser_delete(@raw)
        @raw = Pointer(LibTreeSitter::TSParser).null
        @disposed = true
        raise "incompatible tree-sitter-crystal ABI #{Grammar.abi_version}"
      end
      @@live_parsers.add(1)
    end

    def disposed? : Bool
      @disposed
    end

    def dispose : Nil
      return if @disposed
      @disposed = true
      @@live_parsers.sub(1)
      LibTreeSitter.ts_parser_delete(@raw)
      @raw = Pointer(LibTreeSitter::TSParser).null
    end

    def finalize
      dispose
    end

    def parse(text : String) : Tree
      build(text, LineIndex.new(text), nil)
    end

    # Parses only the byte *ranges* of *text*, as if they were concatenated.
    # Node positions stay in *text* coordinates. Used to look inside macro
    # bodies, which the grammar keeps as opaque `macro_content`.
    def parse_ranges(text : String, ranges : Array(TextRange), line_index : LineIndex = LineIndex.new(text)) : Tree
      ts_ranges = ranges.map do |r|
        LibTreeSitter::TSRange.new(start_byte: r.start, end_byte: r.end,
          start_point: ts_point(line_index.point(r.start)), end_point: ts_point(line_index.point(r.end)))
      end
      unless LibTreeSitter.ts_parser_set_included_ranges(@raw, ts_ranges.to_unsafe, ts_ranges.size)
        raise ArgumentError.new("included ranges must be ordered and non-overlapping")
      end
      build(text, line_index, nil)
    ensure
      LibTreeSitter.ts_parser_set_included_ranges(@raw, Pointer(LibTreeSitter::TSRange).null, 0)
      Syntax.keep_alive(self)
    end

    # Applies *edits* (each in offsets of the text produced by the previous
    # edit, like LSP incremental changes) and reparses incrementally.
    def reparse(old : Tree, edits : Enumerable(TextEdit)) : Tree
      raw = LibTreeSitter.ts_tree_copy(old)
      Syntax.keep_alive(old)
      text = old.text
      index = old.line_index
      edits.each do |edit|
        new_text = edit.apply(text)
        new_index = LineIndex.new(new_text)
        new_end = edit.range.start + edit.new_text.bytesize
        input = LibTreeSitter::TSInputEdit.new(
          start_byte: edit.range.start,
          old_end_byte: edit.range.end,
          new_end_byte: new_end,
          start_point: ts_point(index.point(edit.range.start)),
          old_end_point: ts_point(index.point(edit.range.end)),
          new_end_point: ts_point(new_index.point(new_end)),
        )
        LibTreeSitter.ts_tree_edit(raw, pointerof(input))
        text, index = new_text, new_index
      end
      edited = Tree.new(raw, text, index)
      begin
        tree = build(text, index, edited)
        tree.compute_changed_ranges(edited)
        tree
      ensure
        edited.dispose
      end
    end

    private def build(text : String, index : LineIndex, old : Tree?) : Tree
      old_raw = old ? old.to_unsafe : Pointer(LibTreeSitter::TSTree).null
      raw = LibTreeSitter.ts_parser_parse_string(@raw, old_raw, text, text.bytesize)
      # The parser and old tree must outlive the native call; see keep_alive.
      Syntax.keep_alive(self)
      Syntax.keep_alive(old) if old
      raise "tree-sitter parse failed" if raw.null?
      Tree.new(raw, text, index)
    end

    private def ts_point(p : LineCol) : LibTreeSitter::TSPoint
      LibTreeSitter::TSPoint.new(row: p.line, column: p.column)
    end
  end
end
