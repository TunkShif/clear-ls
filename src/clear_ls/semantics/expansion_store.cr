require "../base/text_range"
require "../items/item"
require "../macros/span_map"
require "../syntax/tree"

module ClearLS::Semantics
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
    )
    end
  end

  # Stores all declaration-level macro expansions for one `DefMap`, parsing
  # expansion CST trees lazily through a bounded LRU cache.
  class ExpansionStore
    MAX_TREES = 256

    getter expansions = [] of Expansion
    @by_file = Hash(FileId, Array(Expansion)).new { |h, k| h[k] = [] of Expansion }
    @trees = {} of UInt32 => Syntax::Tree
    @parser : Syntax::Parser? = nil
    @max_trees : Int32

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

    def tree_cached?(id : UInt32) : Bool
      @trees.has_key?(id)
    end

    def cached_tree_count : Int32
      @trees.size
    end

    # Lazily parses the expanded text for *id*, maintaining a bounded LRU
    # cache of at most `@max_trees` trees (default `MAX_TREES`).
    def tree_for(id : UInt32) : Syntax::Tree?
      exp = @expansions[id]? || return nil
      if tree = @trees.delete(id)
        @trees[id] = tree
        return tree
      end
      parser = (@parser ||= Syntax::Parser.new)
      tree = parser.parse(exp.text)
      if @max_trees > 0
        @trees.shift if @trees.size >= @max_trees
        @trees[id] = tree
      end
      tree
    end

    # Finds the CST node matching *raw_range* inside the parsed tree for *id*.
    def node_at(id : UInt32, raw_range : TextRange) : Syntax::Node?
      tree = tree_for(id) || return nil
      return nil if raw_range.end > tree.text.bytesize
      node = tree.node_at(raw_range.start, raw_range.end, named: true) || return nil
      return node if node.range == raw_range
      nil
    end

    def drop_tree(id : UInt32) : Nil
      @trees.delete(id)
    end
  end
end
