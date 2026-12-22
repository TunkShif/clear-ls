require "./tree"

module ClearLS::Syntax
  # Bounded thread-safe LRU cache for parsed `@[...]` annotation texts.
  #
  # `Items::Item#annotations` stores raw inner strings (`"Flags"`,
  # `"JSON::Field(key: \"id\")"`) so `Cache::Pack` stays compact without
  # serialising CSTs. `DeclTypeRef` (including `ExpansionCache` read
  # validation in `query_digest`) and `IDE::MacroTypeRef` query those
  # annotations repeatedly; because parsing `"@[#{text}]"` depends only on
  # *text*, caching the parsed `annotation_node` and its leading constant
  # path eliminates repeated Tree-sitter parses and per-object parsers.
  #
  # Evicted trees are intentionally left to GC finalization rather than
  # eagerly disposed, because callers may hold `Macros::NodeV` wrappers
  # referencing a returned `Node` across a macro expansion.
  module AnnotationCache
    MAX_ENTRIES = 512

    record Entry, node : Node, const_name : String?

    @@entries = {} of String => Entry?
    @@lock = Mutex.new
    @@parses = Atomic(Int64).new(0_i64)

    def self.parse_count : Int64
      @@parses.get
    end

    def self.clear : Nil
      @@lock.synchronize { @@entries.clear }
    end

    def self.size : Int32
      @@lock.synchronize { @@entries.size }
    end

    # Returns the parsed `Entry` for raw annotation *text* (without `@[` / `]`),
    # or `nil` when `"@[#{text}]"` does not parse as an `annotation_node`.
    def self.get(text : String) : Entry?
      @@lock.synchronize do
        if @@entries.has_key?(text)
          val = @@entries.delete(text)
          @@entries[text] = val
          return val
        end
      end

      entry = parse_uncached(text)

      @@lock.synchronize do
        if @@entries.has_key?(text)
          val = @@entries.delete(text)
          @@entries[text] = val
          return val
        end
        @@entries.shift if @@entries.size >= MAX_ENTRIES
        @@entries[text] = entry
      end
      entry
    end

    private def self.parse_uncached(text : String) : Entry?
      @@parses.add(1)
      tree = Parser.parse("@[#{text}]")
      ann = tree.root.named_children.find(&.kind.annotation_node?)
      unless ann
        tree.dispose
        return nil
      end
      const_name = ann.named_children.find(&.kind.constant?).try(&.text)
      Entry.new(ann, const_name)
    end
  end
end
