require "../base/text_range"
require "../items/item"
require "../macros/span_map"
require "../syntax/tree"
require "./host_read"

module ClearLS::Semantics
  # Synthetic wrapper used when parsing standalone macro expansions inside a
  # `lib` namespace so `fun`, `type`, `struct`, `union`, and `$var` parse cleanly.
  LIB_WRAP_PREFIX = "lib ClearLsLibWrap__\n"
  LIB_WRAP_SUFFIX = "\nend\n"
  LIB_WRAP_OFFSET = LIB_WRAP_PREFIX.bytesize.to_u32

  # One declaration-level macro expansion stored inside a `DefMap`.
  class Expansion
    getter id : UInt32
    getter call_file : FileId
    property call_range : TextRange
    getter macro_name : String
    getter macro_site : Site
    property text : String
    property span_map : Macros::SpanMap
    getter root_items : Array(Items::Item)
    property raw_fingerprint : UInt64
    getter mapped_namespaces = [] of {FileId, TextRange, TypeId}
    # Every reflection answer (`DeclHost#reads`) the expansion used. The
    # in-place early cutoff accepts a re-expansion only when its reads are
    # covered by these (`DeclHost.reads_covered?`).
    property reads : Array(HostRead) = [] of HostRead
    getter? skipped_file : Bool = false
    # Type `@type` and unqualified constants were resolved in. Qualified
    # calls use the receiver; receiverless calls use the install scope.
    getter eval_scope : TypeId? = nil
    # Namespace the expansion was installed into (`ns` in `DefMapBuilder`).
    getter owner_ns : TypeId = DefMap::PROGRAM
    getter? mutates_constants : Bool = false
    property raw_structural_fingerprint : UInt64 = 0_u64
    getter parent_id : UInt32? = nil
    property call_text_hash : UInt64 = 0_u64
    getter call_order : UInt32? = nil
    getter? wrap_lib : Bool = false

    def initialize(
      @id : UInt32,
      @call_file : FileId,
      @call_range : TextRange,
      @macro_name : String,
      @macro_site : Site,
      @text : String,
      @span_map : Macros::SpanMap,
      @root_items : Array(Items::Item) = [] of Items::Item,
      @raw_fingerprint : UInt64 = 0_u64,
      @mapped_namespaces : Array({FileId, TextRange, TypeId}) = [] of {FileId, TextRange, TypeId},
      @reads : Array(HostRead) = [] of HostRead,
      @skipped_file : Bool = false,
      @eval_scope : TypeId? = nil,
      @owner_ns : TypeId = DefMap::PROGRAM,
      @mutates_constants : Bool = false,
      @raw_structural_fingerprint : UInt64 = 0_u64,
      @parent_id : UInt32? = nil,
      @call_text_hash : UInt64 = 0_u64,
      @call_order : UInt32? = nil,
      @wrap_lib : Bool = false,
    )
    end

    # Reflection-free: the expansion read no flag, version, path, or type.
    def pure? : Bool
      @reads.empty?
    end
  end

  # Stores all declaration-level macro expansions for one `DefMap`, parsing
  # expansion CST trees lazily through a bounded LRU cache.
  class ExpansionStore
    MAX_TREES = 256

    getter expansions = [] of Expansion
    @by_file = Hash(FileId, Array(Expansion)).new { |h, k| h[k] = [] of Expansion }
    @trees = {} of UInt32 => Syntax::Tree
    @max_trees : Int32
    # Source ranges of `{% if %}` / `{% begin %}` that expanded. Raw lowered
    # items inside them are the static fallback of both branches.
    @suppressed_inline = {} of FileId => Array(TextRange)
    # Source ranges of built-in calls replaced by a user macro expansion.
    @shadowed_builtins = {} of FileId => Array(TextRange)

    def initialize(@max_trees : Int32 = MAX_TREES)
    end

    def empty? : Bool
      @expansions.empty?
    end

    def size : Int32
      @expansions.size
    end

    def add(
      call_file : FileId,
      call_range : TextRange,
      macro_name : String,
      macro_site : Site,
      text : String,
      span_map : Macros::SpanMap,
      root_items : Array(Items::Item) = [] of Items::Item,
      raw_fingerprint : UInt64 = 0_u64,
      mapped_namespaces : Array({FileId, TextRange, TypeId}) = [] of {FileId, TextRange, TypeId},
      *,
      reads : Array(HostRead) = [] of HostRead,
      skipped_file : Bool = false,
      eval_scope : TypeId? = nil,
      owner_ns : TypeId = DefMap::PROGRAM,
      mutates_constants : Bool = false,
      raw_structural_fingerprint : UInt64 = 0_u64,
      parent_id : UInt32? = nil,
      call_text_hash : UInt64 = 0_u64,
      call_order : UInt32? = nil,
      wrap_lib : Bool = false,
    ) : Expansion
      id = @expansions.size.to_u32
      exp = Expansion.new(
        id,
        call_file,
        call_range,
        macro_name,
        macro_site,
        text,
        span_map,
        root_items,
        raw_fingerprint,
        mapped_namespaces,
        reads,
        skipped_file,
        eval_scope,
        owner_ns,
        mutates_constants,
        raw_structural_fingerprint,
        parent_id,
        call_text_hash,
        call_order,
        wrap_lib,
      )
      @expansions << exp
      @by_file[call_file] << exp
      exp
    end

    def [](id : UInt32) : Expansion
      @expansions[id]
    end

    def []?(id : UInt32) : Expansion?
      @expansions[id]?
    end

    def for_file(file : FileId) : Array(Expansion)
      @by_file[file]? || [] of Expansion
    end

    def record_suppressed_inline(file : FileId, range : TextRange) : Nil
      (@suppressed_inline[file] ||= [] of TextRange) << range
    end

    def record_shadowed_builtin(file : FileId, range : TextRange) : Nil
      (@shadowed_builtins[file] ||= [] of TextRange) << range
    end

    def suppressed_inline_ranges(file : FileId) : Array(TextRange)
      @suppressed_inline[file]? || [] of TextRange
    end

    def shadowed_builtin_ranges(file : FileId) : Array(TextRange)
      @shadowed_builtins[file]? || [] of TextRange
    end

    def remap_suppression_ranges(file : FileId, pairs : Array({TextRange, TextRange})) : Nil
      inline = @suppressed_inline[file]?
      builtin = @shadowed_builtins[file]?
      return unless inline || builtin

      moved = pairs.to_h
      inline.try &.map! { |r| moved[r]? || r }
      builtin.try &.map! { |r| moved[r]? || r }
    end

    def tree_cached?(id : UInt32) : Bool
      @trees.has_key?(id)
    end

    def cached_tree_count : Int32
      @trees.size
    end

    # Seeds an already-parsed CST for *id* (e.g. an expansion that defines a
    # macro or `finished` hook) into the LRU cache to avoid re-parsing it
    # later when `node_at` loads the generated macro body.
    def seed_tree(id : UInt32, tree : Syntax::Tree) : Bool
      return false if @max_trees <= 0 || @trees.has_key?(id)
      @trees.shift if @trees.size >= @max_trees
      @trees[id] = tree
      true
    end

    # Lazily parses the expanded text for *id*, maintaining a bounded LRU
    # cache of at most `@max_trees` trees (default `MAX_TREES`).
    def tree_for(id : UInt32) : Syntax::Tree?
      exp = @expansions[id]? || return nil
      if tree = @trees.delete(id)
        @trees[id] = tree
        return tree
      end
      source = exp.wrap_lib? ? "#{LIB_WRAP_PREFIX}#{exp.text}#{LIB_WRAP_SUFFIX}" : exp.text
      tree = Syntax::Parser.parse(source)
      if @max_trees > 0
        @trees.shift if @trees.size >= @max_trees
        @trees[id] = tree
      end
      tree
    end

    # Finds the CST node matching *raw_range* inside the parsed tree for *id*.
    def node_at(id : UInt32, raw_range : TextRange) : Syntax::Node?
      exp = @expansions[id]? || return nil
      tree = tree_for(id) || return nil
      target = if exp.wrap_lib?
                 TextRange.new(raw_range.start + LIB_WRAP_OFFSET, raw_range.end + LIB_WRAP_OFFSET)
               else
                 raw_range
               end
      return nil if target.end > tree.text.bytesize
      node = tree.node_at(target.start, target.end, named: true) || return nil
      return node if node.range == target
      nil
    end

    def drop_tree(id : UInt32) : Nil
      @trees.delete(id)
    end

    def memory_stats
      text_bytes = 0_i64
      @expansions.each { |e| text_bytes += e.text.bytesize }
      {
        expansions:   @expansions.size,
        cached_trees: @trees.size,
        text_bytes:   text_bytes,
      }
    end
  end
end
