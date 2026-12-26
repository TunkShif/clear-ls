require "log"
require "./def_map"
require "./decl_host"
require "./build_stats"
require "../base/stable_hash"
require "../base/line_index"
require "../syntax"

module ClearLS::Semantics
  # Structured telemetry emitted for a failed declaration-level expansion
  # when `DefMapBuilder#on_failure` is set (zero allocations when nil).
  record ExpansionFailure,
    phase : String,
    reason : String,
    macro_name : String,
    macro_file : String?,
    call_file : String?,
    call_line : Int32,
    depth : Int32,
    snippet : String? = nil

  # Session-level bounded LRU cache of declaration-level macro expansions,
  # persisting across `DefMap` rebuilds on `Workspace::Index`.
  #
  # The key uses the scope's `full_name` (not its numeric `TypeId`) and the
  # lowering `owner_kind`, so a new type earlier in the program does not
  # invalidate every entry. A hit clones `Entry#raw_tree` instead of parsing
  # and lowering the expansion again.
  #
  # Entries are validated on lookup via `DeclHost.validate_reads?` so any
  # change to a reflected type, constant, method, flag, or compiler version
  # invalidates the cached result automatically.
  class ExpansionCache
    MAX_ENTRIES = 65_536
    MAX_BYTES   = 64 * 1024 * 1024

    record Key,
      macro_file : FileId,
      macro_range : TextRange,
      macro_fingerprint : UInt64,
      call_file : FileId,
      call_range : TextRange,
      call_text_hash : UInt64,
      scope_full_name : String,
      owner_kind : UInt8

    record Entry,
      text : String?,
      span_map : Macros::SpanMap?,
      raw_fingerprint : UInt64,
      reads : Array(HostRead),
      failed : Bool = false,
      skipped_file : Bool = false,
      raw_tree : Items::ItemTree? = nil

    getter hits = 0
    getter misses = 0
    getter persistent_hits = 0
    getter total_bytes : Int64 = 0_i64

    @entries = {} of Key => Entry
    @max_entries : Int32
    @max_bytes : Int32

    def initialize(@max_entries : Int32 = MAX_ENTRIES, @max_bytes : Int32 = MAX_BYTES)
    end

    def size : Int32
      @entries.size
    end

    def clear : Nil
      @entries.clear
      @hits = 0
      @misses = 0
      @persistent_hits = 0
      @total_bytes = 0_i64
    end

    def lookup(
      key : Key,
      def_map : DefMap,
      flags : Set(String),
      crystal_version : String?,
      node_loader : Site -> Syntax::Node?,
    ) : Entry?
      lookup(key, def_map, flags, crystal_version, node_loader) { nil }
    end

    def lookup(
      key : Key,
      def_map : DefMap,
      flags : Set(String),
      crystal_version : String?,
      node_loader : Site -> Syntax::Node?,
      &persistent_probe : -> Entry?
    ) : Entry?
      if entry = @entries.delete(key)
        if DeclHost.validate_reads?(entry.reads, def_map, flags, crystal_version, node_loader)
          @entries[key] = entry
          @hits += 1
          return entry
        end
        release_bytes(entry)
      end
      if persisted = yield
        store(key, persisted)
        @persistent_hits += 1
        return persisted
      end
      @misses += 1
      nil
    end

    def store(key : Key, entry : Entry) : Nil
      return if @max_entries <= 0
      bytes = entry_bytes(entry)
      # One entry larger than the budget is never stored.
      return if bytes > @max_bytes.to_i64
      if old = @entries.delete(key)
        release_bytes(old)
      end
      while !@entries.empty? && (@entries.size >= @max_entries || @total_bytes + bytes > @max_bytes)
        release_bytes(@entries.shift.not_nil![1])
      end
      @entries[key] = entry
      @total_bytes += bytes
    end

    private def entry_bytes(entry : Entry) : Int64
      bytes = (entry.text.try(&.bytesize) || 0).to_i64
      bytes += entry.reads.size.to_i64 * 64
      if span_map = entry.span_map
        bytes += span_map.segments.size.to_i64 * sizeof(Macros::SpanSegment)
      end
      if tree = entry.raw_tree
        # Approximate the retained declarations and their side tables,
        # including those nested inside generated types.
        bytes += tree.requires.size.to_i64 * 64 + tree.mixins.size.to_i64 * 64
        bytes += tree.macro_calls.size.to_i64 * 128 + tree.inline_macros.size.to_i64 * 96
        tree.each_item do |item|
          bytes += 256 + item.mixins.size.to_i64 * 64
          bytes += item.macro_calls.size.to_i64 * 128 + item.inline_macros.size.to_i64 * 96
        end
      end
      bytes
    end

    private def release_bytes(entry : Entry) : Nil
      @total_bytes -= entry_bytes(entry)
      @total_bytes = 0_i64 if @total_bytes < 0
    end
  end

  # Builds a `DefMap` by walking a program view in Crystal program order:
  # prelude, then view roots, visiting each `require` at its exact statement
  # position once per file, and expanding declaration-level macro calls in
  # place against the partial `DefMap`.
  class DefMapBuilder
    # Summary of plain `def` additions, signature edits, and removals applied
    # in place, used by `IDE::Typing#invalidate_summaries` to invalidate only
    # affected defs and callers.
    record DefChanges,
      removed_items : Array(UInt64) = [] of UInt64,
      changed_names : Set(String) = Set(String).new do
      def empty? : Bool
        @removed_items.empty? && @changed_names.empty?
      end
    end

    # Prepared non-macro-call / plain-`def` update against one `DefMap`,
    # validated read-only before mutating any map or splicing `ItemTree`.
    record InPlaceDefPlan,
      def_map : DefMap,
      file : FileId,
      statement_pairs : Array({TextRange, TextRange}),
      move_pairs : Array({Items::Item, Items::Item}),
      children_splices : Array({Items::Item, Array(Items::Item)}),
      merged_root_items : Array(Items::Item),
      added_defs : Array({TypeId, Items::Item}),
      removed_defs : Array({TypeId, Items::Item})

    MAX_DEPTH               =      32
    MAX_EXPANSIONS          =  50_000
    STEP_LIMIT              = 100_000
    MAX_OUTPUT              = 256 * 1024
    MAX_FINISHED_HOOKS      =  5_000
    MAX_FINISHED_EXPANSIONS = 10_000
    MAX_NESTED_PER_ROOT     =  2_000
    MAX_EXPANSION_BYTES     = 64_i64 * 1024 * 1024
    MAX_EXPANSION_TIME      = 30.seconds
    DEFAULT_YIELD_INTERVAL  = 5.milliseconds

    VIRTUAL_FILE_ID = FileId.new(UInt32::MAX)

    # Visibility applies to the whole expansion scope. Docs and annotations
    # travel with its first declaration or nested expansion only.
    private class CallMetadata
      def initialize(@visibility : Items::Visibility, @doc : String?, @annotations : Array(String))
      end

      def forward(visibility : Items::Visibility, doc : String?, annotations : Array(String)) : CallMetadata
        inherited_doc, inherited_annotations = take
        CallMetadata.new(visibility.public? ? @visibility : visibility,
          doc || inherited_doc, (inherited_annotations + annotations).uniq)
      end

      def apply(item : Items::Item) : Nil
        return if item.origin.assigned_or_param?
        doc, annotations = take
        item.apply_call_metadata(@visibility, doc, annotations)
      end

      private def take : {String?, Array(String)}
        doc, annotations = @doc, @annotations
        @doc = nil
        @annotations = [] of String
        {doc, annotations}
      end
    end

    getter visited = Set(FileId).new
    getter expansion_count = 0
    # Counters for `#stats`; reset by `#build`.
    @stored_expansions = 0
    @main_expansions = 0
    @finished_expansions = 0
    @in_finished_hooks = false
    @root_nested_expansions = 0
    @root_capped_this_root = false
    @deadline : Time::Instant? = nil
    @failed_expansions = 0
    @expansion_bytes = 0_i64
    @expansions_capped = false
    @hooks_capped = false
    @bytes_capped = false
    @timed_out = false
    @root_capped = false
    @max_finished_expansions : Int32

    @def_map : DefMap
    @text_cache = {} of FileId => String?
    private BUILTIN_NAMES = Set{
      "getter", "getter?", "getter!", "setter", "property", "property?", "property!",
      "class_getter", "class_getter?", "class_getter!", "class_setter",
      "class_property", "class_property?", "class_property!",
      "record", "forward_missing_to",
    }
    private BANG_ACCESSOR_NAMES = Set{
      "getter!", "property!", "class_getter!", "class_property!",
    }

    @line_index_cache = {} of FileId => LineIndex
    @node_cache = {} of {FileId, TextRange} => Syntax::Node?
    @known_macro_names = Set(String).new
    @shadowed_builtins = Set(String).new
    @node_loader : Site -> Syntax::Node?
    @types_with_inherited = Set(TypeId).new
    @types_with_included = Set(TypeId).new
    @types_with_extended = Set(TypeId).new
    @types_with_method_added = Set(TypeId).new
    @finished_hooks = [] of {Site, TypeId}
    @inherited_fired = Set({TypeId, TypeId}).new
    # Crystal's `TopLevelVisitor` uses one global guard: a `def` emitted by
    # any `method_added` hook does not re-enter any `method_added` hook.
    @method_added_running = false
    # `{% skip_file %}` stops the `walk_scope` that is running, not the
    # whole file. Nested type bodies save and clear it; an expansion
    # propagates it to the scope that invoked the expansion.
    @skip_current_scope = false
    @syntax_trees = {} of FileId => Syntax::Tree
    @range_trees = [] of Syntax::Tree
    @pinned_tree_ids = Set(UInt64).new
    @next_yield : Time::Instant? = nil
    @yield_ops = 0

    def initialize(
      @flags : Set(String),
      @file_tree : FileId -> Items::ItemTree?,
      @file_path : FileId -> String?,
      @file_text : FileId -> String?,
      @resolve_require : (String, String) -> Array(FileId),
      *,
      @crystal_version : String? = nil,
      @cache : ExpansionCache? = nil,
      @stdlib_file : FileId -> Bool = ->(_f : FileId) { false },
      @persistent_lookup : Proc(ExpansionCache::Key, Proc(Array(HostRead), Bool), ExpansionCache::Entry?)? = nil,
      @persistent_record : Proc(ExpansionCache::Key, ExpansionCache::Entry, Nil)? = nil,
      @max_expansions : Int32 = MAX_EXPANSIONS,
      @max_finished_hooks : Int32 = MAX_FINISHED_HOOKS,
      max_finished_expansions : Int32? = nil,
      @max_nested_per_root : Int32 = MAX_NESTED_PER_ROOT,
      @max_expansion_bytes : Int64 = MAX_EXPANSION_BYTES,
      @max_expansion_time : Time::Span? = MAX_EXPANSION_TIME,
      @on_failure : Proc(ExpansionFailure, Nil)? = nil,
      @on_yield : Proc(Nil)? = nil,
      @yield_interval : Time::Span = DEFAULT_YIELD_INTERVAL,
      @stdout_io : IO? = nil,
    )
      @max_finished_expansions = max_finished_expansions ||
                                 (@max_expansions <= 0 ? 0 : Math.max(MAX_FINISHED_EXPANSIONS, @max_expansions // 5))
      @def_map = DefMap.new(@flags)
      @node_loader = ->(site : Site) { load_site_node(@def_map, site) }
    end

    private def record_failure(
      phase : String,
      reason : String?,
      macro_name : String,
      macro_file : FileId?,
      call_file : FileId,
      call_range : TextRange,
      depth : Int32,
      snippet : String? = nil,
    ) : Nil
      @failed_expansions += 1
      cb = @on_failure || return
      call_path = @file_path.call(call_file)
      macro_path = macro_file.try { |f| @file_path.call(f) }
      line = line_of_offset(call_file, call_range.start)
      preview = snippet.try { |s|
        compact = s.strip.gsub(/\s+/, " ")
        compact.size > 140 ? "#{compact[0, 140]}..." : compact
      }
      cb.call(ExpansionFailure.new(
        phase: phase,
        reason: reason || phase,
        macro_name: macro_name,
        macro_file: macro_path,
        call_file: call_path,
        call_line: line,
        depth: depth,
        snippet: preview,
      ))
    end

    private def line_of_offset(file : FileId, offset : UInt32) : Int32
      text = read_file_text(file) || return 1
      li = line_index_for(file, text)
      (li.point(offset).line + 1).to_i
    end

    # Walks *roots* (typically `[prelude] + view_roots`) in program order,
    # followed by any unvisited files in *extra* (for `library_view`).
    def build(roots : Array(FileId), extra : Array(FileId) = [] of FileId) : DefMap
      @def_map = DefMap.new(@flags)
      @visited.clear
      @expansion_count = 0
      @stored_expansions = 0
      @main_expansions = 0
      @finished_expansions = 0
      @in_finished_hooks = false
      @root_nested_expansions = 0
      @root_capped_this_root = false
      @failed_expansions = 0
      @expansion_bytes = 0_i64
      @expansions_capped = false
      @hooks_capped = false
      @bytes_capped = false
      @timed_out = false
      @root_capped = false
      @deadline = @max_expansion_time.try { |t| t > Time::Span::ZERO ? Time.instant + t : nil }
      @known_macro_names.clear
      @shadowed_builtins.clear
      @types_with_inherited.clear
      @types_with_included.clear
      @types_with_extended.clear
      @types_with_method_added.clear
      @finished_hooks.clear
      @inherited_fired.clear
      @method_added_running = false
      @skip_current_scope = false
      @syntax_trees.clear
      @range_trees.clear
      @pinned_tree_ids.clear
      @yield_ops = 0
      @next_yield = @on_yield ? (@yield_interval > Time::Span::ZERO ? Time.instant + @yield_interval : Time.instant) : nil
      @node_loader = ->(site : Site) { load_site_node(@def_map, site) }

      roots.each { |f| walk_file(f) }
      extra.each { |f| walk_file(f) }
      run_finished_hooks
      @def_map.stats = stats
      s = @def_map.stats
      Log.debug { "def map: #{s}" }
      Log.warn { "def map: #{s}" } if s.any_capped?
      @def_map
    ensure
      @node_cache.clear
      dispose_owned_trees
    end

    private def dispose_owned_trees : Nil
      @range_trees.each do |t|
        t.dispose unless @pinned_tree_ids.includes?(t.object_id)
      end
      @range_trees.clear
      @syntax_trees.each_value do |t|
        t.dispose unless @pinned_tree_ids.includes?(t.object_id)
      end
      @syntax_trees.clear
    end

    private def defines_macro?(tree : Items::ItemTree) : Bool
      tree.each_item do |item|
        return true if item.kind.macro?
      end
      false
    end

    # Totals for the last `#build`.
    def stats : BuildStats
      BuildStats.new(
        @stored_expansions,
        @expansion_bytes,
        @failed_expansions,
        @expansions_capped,
        @hooks_capped,
        @bytes_capped,
        @timed_out,
        @root_capped,
      )
    end

    # Local early cutoff for `Workspace::Index#update`: when an edit keeps
    # `structural_fingerprint` equal and changes only `MacroCall#text_hash`,
    # re-expands the changed calls against *def_map*. If every re-expanded
    # declaration fingerprint matches its previous `raw_fingerprint`, updates
    # item ranges, `SpanMap`s, and `mapped_namespaces` in place and returns
    # `true` (avoiding a full `DefMap` rebuild).
    def try_update_in_place(
      def_map : DefMap,
      file : FileId,
      old_tree : Items::ItemTree,
      new_tree : Items::ItemTree,
      new_text : String,
      *,
      move_tree : Bool = true,
      def_changes : DefChanges? = nil,
    ) : Bool
      return false if old_tree.fingerprint == new_tree.fingerprint
      if old_tree.structural_fingerprint != new_tree.structural_fingerprint
        plan = prepare_non_macro_or_def_update(def_map, file, old_tree, new_tree, new_text) || return false
        DefMapBuilder.apply_tree_splice(old_tree, new_tree, plan) if move_tree
        DefMapBuilder.apply_def_map_plan(plan, def_changes)
        return true
      end

      old_calls = [] of {Items::MacroCall, TypeId}
      new_calls = [] of Items::MacroCall
      old_inlines = [] of Items::InlineMacro
      new_inlines = [] of Items::InlineMacro
      old_to_new_item = {} of UInt64 => Items::Item

      return false unless collect_matching_calls(
                            def_map,
                            old_tree.items,
                            new_tree.items,
                            old_tree.macro_calls,
                            new_tree.macro_calls,
                            old_tree.inline_macros,
                            new_tree.inline_macros,
                            DefMap::PROGRAM,
                            old_calls,
                            new_calls,
                            old_inlines,
                            new_inlines,
                            old_to_new_item,
                          )

      file_exps = def_map.expansions.for_file(file)
      new_line_index = LineIndex.new(new_text)
      file_str = @file_path.call(file) || ""
      loader = ->(site : Site) do
        if site.file == file && site.item.expansion.nil? && !site.item.origin.compiler?
          r = old_to_new_item[site.item.object_id]?.try(&.range) || site.item.range
          parse_node_from_text(new_text, new_line_index, r)
        else
          load_site_node(def_map, site)
        end
      end

      prepared_updates = [] of {Expansion, TextRange, String, Macros::SpanMap, Array(Items::Item), Array({FileId, TextRange, TypeId}), UInt64}
      reused_shifts = [] of {Array(Expansion), TextRange, TextRange}
      updated_ids = Set(UInt32).new
      changed_count = 0

      old_calls.each_with_index do |(old_call, scope_ns), idx|
        new_call = new_calls[idx]
        return false unless old_call.name == new_call.name &&
                            old_call.receiver == new_call.receiver &&
                            old_call.order == new_call.order &&
                            old_call.builtin == new_call.builtin

        if old_call.text_hash != new_call.text_hash
          # A later macro can depend on the real source of a yielded def
          # even when this expansion is pure and its declarations match.
          if bodies = def_map.reflected_def_bodies[file]?
            range = old_call.range
            return false if bodies.any? { |r, _| range.covers?(r) || (r.start < range.end && range.start < r.end) }
          end
          next if Items::Cond.all(old_call.conditions, @flags) == false
          changed_count += 1

          matching = file_exps.select { |e| old_call.range.covers?(e.call_range) }
          roots = matching.select { |e| e.parent_id.nil? }
          return false unless roots.size == 1
          root_exp = roots[0]
          return false unless root_exp.call_range == old_call.range
          return false unless all_descendants_of_root?(matching, root_exp.id)

          root_call_node = parse_call_from_text(new_text, new_line_index, new_call.range)
          return false unless root_call_node

          return false unless prepare_expansion_tree_update(
                                def_map: def_map,
                                file: file,
                                exp: root_exp,
                                new_call_node: root_call_node,
                                new_call_range: new_call.range,
                                new_call_text_hash: new_call.text_hash,
                                scope_ns: scope_ns,
                                parent_span_map: nil,
                                matching: matching,
                                old_to_new_item: old_to_new_item,
                                new_text: new_text,
                                new_line_index: new_line_index,
                                file_str: file_str,
                                loader: loader,
                                prepared_updates: prepared_updates,
                                reused_shifts: reused_shifts,
                                updated_ids: updated_ids,
                              )
        end
      end

      return false if changed_count == 0

      statement_pairs = [] of {TextRange, TextRange}
      DefMapBuilder.collect_statement_pairs(old_tree, new_tree, statement_pairs)
      DefMapBuilder.shift_expansions_with_pairs(def_map, file, statement_pairs, updated_ids)
      reused_shifts.each do |(subtree, old_r, new_r)|
        subtree.each do |exp|
          DefMapBuilder.apply_reused_shift(exp, file, old_r, new_r, statement_pairs)
        end
      end
      prepared_updates.each do |(exp, new_call_range, new_exp_text, new_span_map, new_items, new_mapped_ns, new_text_hash)|
        exp.root_items.each_with_index do |old_item, i|
          old_item.move_to(new_items[i])
          sync_expansion_refs(old_item, new_items[i])
        end
        exp.call_range = new_call_range
        exp.call_text_hash = new_text_hash
        exp.text = new_exp_text
        exp.span_map = new_span_map
        exp.mapped_namespaces.replace(new_mapped_ns)
        def_map.expansions.drop_tree(exp.id)
      end

      old_tree.move_to(new_tree) if move_tree
      def_map.positions_changed
      true
    ensure
      @node_cache.clear
      dispose_owned_trees
    end

    # Validates and plans an in-place update for edits that keep everything
    # except non-macro constant-receiver calls and plain `def`s unchanged.
    # Mutates neither *def_map* nor *old_tree*; call `apply_tree_splice` and
    # `apply_def_map_plan` after every live view's `DefMap` succeeds.
    def prepare_non_macro_or_def_update(
      def_map : DefMap,
      file : FileId,
      old_tree : Items::ItemTree,
      new_tree : Items::ItemTree,
      new_text : String? = nil,
    ) : InPlaceDefPlan?
      file_exps = def_map.expansions.for_file(file)
      statement_pairs = [] of {TextRange, TextRange}
      move_pairs = [] of {Items::Item, Items::Item}
      children_splices = [] of {Items::Item, Array(Items::Item)}
      added_defs = [] of {TypeId, Items::Item}
      removed_defs = [] of {TypeId, Items::Item}

      merged_root_items = collect_non_macro_or_def_scope(
        def_map: def_map,
        file: file,
        file_exps: file_exps,
        old_items: old_tree.items,
        new_items: new_tree.items,
        old_reqs: old_tree.requires,
        new_reqs: new_tree.requires,
        old_top_mixins: old_tree.mixins,
        new_top_mixins: new_tree.mixins,
        old_mixins: nil,
        new_mixins: nil,
        old_calls: old_tree.macro_calls,
        new_calls: new_tree.macro_calls,
        old_inlines: old_tree.inline_macros,
        new_inlines: new_tree.inline_macros,
        ns: DefMap::PROGRAM,
        statement_pairs: statement_pairs,
        move_pairs: move_pairs,
        children_splices: children_splices,
        added_defs: added_defs,
        removed_defs: removed_defs,
      ) || return nil

      if bodies = def_map.reflected_def_bodies[file]?
        moved = statement_pairs.to_h
        text = new_text || @file_text.call(file)
        bodies.each do |old_r, hash|
          new_r = moved[old_r]? || return nil
          if text
            return nil if new_r.end > text.bytesize
            return nil if StableHash.hash(text.byte_slice(new_r.start, new_r.size)) != hash
          end
        end
      end

      unless added_defs.empty? && removed_defs.empty?
        return nil unless can_apply_def_edits_in_place?(
                            def_map, file, new_tree, statement_pairs, added_defs, removed_defs
                          )
      end

      InPlaceDefPlan.new(
        def_map: def_map,
        file: file,
        statement_pairs: statement_pairs,
        move_pairs: move_pairs,
        children_splices: children_splices,
        merged_root_items: merged_root_items,
        added_defs: added_defs,
        removed_defs: removed_defs,
      )
    end

    # Splices *old_tree* to match *new_tree* while preserving unchanged `Item`
    # object identities so existing `Summaries` and `DefMap` sites stay valid.
    # Run before `apply_def_map_plan` so `insert_member` sees new offsets.
    def self.apply_tree_splice(old_tree : Items::ItemTree, new_tree : Items::ItemTree, plan : InPlaceDefPlan) : Nil
      plan.move_pairs.each { |(old_it, new_it)| old_it.move_shallow_to(new_it) }
      plan.children_splices.each { |(old_ns, merged_children)| old_ns.children.replace(merged_children) }
      old_tree.items.replace(plan.merged_root_items)
      old_tree.requires.replace(new_tree.requires)
      old_tree.mixins.replace(new_tree.mixins)
      old_tree.macro_calls.replace(new_tree.macro_calls)
      old_tree.inline_macros.replace(new_tree.inline_macros)
    end

    # Applies a validated `InPlaceDefPlan` to its `DefMap` and records any
    # removed item IDs and changed method names in *def_changes*.
    def self.apply_def_map_plan(plan : InPlaceDefPlan, def_changes : DefChanges? = nil) : Nil
      map = plan.def_map
      file = plan.file
      capturing_touched = false

      plan.removed_defs.each do |(ns, old_d)|
        map.remove_member(ns, file, old_d)
        capturing_touched ||= has_named_block_param?(old_d)
        if dc = def_changes
          dc.removed_items << old_d.object_id unless dc.removed_items.includes?(old_d.object_id)
          dc.changed_names << old_d.name
        end
      end

      plan.added_defs.each do |(ns, new_d)|
        map.insert_member(ns, file, new_d)
        capturing_touched ||= has_named_block_param?(new_d)
        def_changes.try { |dc| dc.changed_names << new_d.name }
      end

      map.capturing_names = nil if capturing_touched
      shift_expansions_with_pairs(map, file, plan.statement_pairs)
      map.positions_changed
    end

    private def self.has_named_block_param?(item : Items::Item) : Bool
      sig = item.signature || return false
      sig.params.any? { |p| p.kind.block? && !p.name.nil? }
    end

    private def prepare_expansion_tree_update(
      *,
      def_map : DefMap,
      file : FileId,
      exp : Expansion,
      new_call_node : Syntax::Node,
      new_call_range : TextRange,
      new_call_text_hash : UInt64,
      scope_ns : TypeId,
      parent_span_map : Macros::SpanMap?,
      matching : Array(Expansion),
      old_to_new_item : Hash(UInt64, Items::Item),
      new_text : String,
      new_line_index : LineIndex,
      file_str : String,
      loader : Site -> Syntax::Node?,
      prepared_updates : Array({Expansion, TextRange, String, Macros::SpanMap, Array(Items::Item), Array({FileId, TextRange, TypeId}), UInt64}),
      reused_shifts : Array({Array(Expansion), TextRange, TextRange}),
      updated_ids : Set(UInt32),
    ) : Bool
      # `{% skip_file %}` can drop later declarations without changing
      # the raw fingerprint. Constant mutations depend on side effects.
      return false if exp.skipped_file? || exp.mutates_constants?
      return false if exp.macro_site.item.expansion && exp.macro_site.file == file

      macro_def = if exp_ref = exp.macro_site.item.expansion
                    def_map.expansions.node_at(exp_ref[0], exp_ref[1])
                  elsif exp.macro_site.file == file
                    mrange = old_to_new_item[exp.macro_site.item.object_id]?.try(&.range) || exp.macro_site.item.range
                    parse_node_from_text(new_text, new_line_index, mrange)
                  else
                    parse_node_at(exp.macro_site.file, exp.macro_site.item.range)
                  end
      return false unless macro_def && macro_def.kind.macro_def?

      eval_scope = exp.eval_scope || scope_ns
      host = DeclHost.new(
        def_map,
        eval_scope,
        file,
        flags: @flags,
        crystal_version: @crystal_version,
        node_loader: loader,
        file_path: @file_path,
      )
      caller_host : DeclHost? = nil
      if eval_scope != scope_ns && new_call_node.text.includes?("{{")
        caller_host = DeclHost.new(
          def_map,
          scope_ns,
          file,
          flags: @flags,
          crystal_version: @crystal_version,
          node_loader: loader,
          file_path: @file_path,
        )
      end
      call_file_arg = parent_span_map ? VIRTUAL_FILE_ID : file
      macro_file_arg = exp.macro_site.item.expansion ? VIRTUAL_FILE_ID : exp.macro_site.file
      res = Macros::Expander.new(host, step_limit: STEP_LIMIT, max_output: MAX_OUTPUT, stdout_io: @stdout_io)
        .expand_with_spans(macro_def, new_call_node, file_str, call_file_arg, macro_file_arg, caller_host: caller_host)
      return false if !res.ok? || res.skipped_file?
      # `def_map` is the finished map, not the partial map at this call's
      # program point. Declarations before that point are unchanged, so
      # when every question the new expansion asks got the same answer
      # in the original expansion, a full rebuild would see the same
      # answers and follow the same path. A new question, or an answer
      # that differs only because later declarations now exist (for
      # example `@type.methods`), falls back to a rebuild.
      fresh_reads = caller_host ? (caller_host.reads + host.reads) : host.reads
      return false unless DeclHost.reads_covered?(fresh_reads, exp.reads)
      begin
        return false if host.mutated_constants? || (caller_host.try(&.mutated_constants?) || false)
      rescue Macros::Failed
        return false
      end

      new_exp_text = res.text.not_nil!
      span_map = retag_synthesized_macro(res.span_map.not_nil!, exp.macro_site)
      new_span_map = parent_span_map ? parent_span_map.compose(span_map, VIRTUAL_FILE_ID) : span_map
      parse_src = exp.wrap_lib? ? "#{LIB_WRAP_PREFIX}#{new_exp_text}#{LIB_WRAP_SUFFIX}" : new_exp_text
      Syntax::Parser.with_tree(parse_src) do |new_cst|
        return false if new_cst.has_error?

        new_child_tree = if exp.wrap_lib?
                           unwrap_lib_tree(Items::Lower.lower(new_cst, skip_dynamic_fallback: true)) || return false
                         else
                           Items::Lower.lower(new_cst, owner_kind_for(def_map, scope_ns), skip_dynamic_fallback: true)
                         end
        if has_inline_macros?(new_child_tree)
          return false unless new_child_tree.fingerprint == exp.raw_fingerprint
        else
          return false unless new_child_tree.structural_fingerprint == exp.raw_structural_fingerprint
        end
        return false unless new_child_tree.items.size == exp.root_items.size

        new_raw_ranges = {} of UInt64 => TextRange
        new_item_files = {} of UInt64 => FileId
        new_child_tree.items.each do |it|
          map_item_spans(it, new_span_map, exp.id, new_raw_ranges, new_item_files)
        end

        new_mapped_ns = [] of {FileId, TextRange, TypeId}
        return false unless collect_updated_mapped_namespaces(
                              def_map,
                              exp.root_items,
                              new_child_tree.items,
                              scope_ns,
                              new_span_map,
                              new_raw_ranges,
                              new_mapped_ns,
                            )

        prepared_updates << {exp, new_call_range, new_exp_text, new_span_map, new_child_tree.items, new_mapped_ns, new_call_text_hash}
        updated_ids << exp.id

        child_exps = matching.select { |e| e.parent_id == exp.id }
        return false if child_exps.any? { |c| c.call_order.nil? }

        nested_calls = [] of {Items::MacroCall, TypeId}
        return false unless collect_tree_macro_calls(def_map, new_child_tree, scope_ns, nested_calls)

        child_by_key = {} of {TypeId, UInt32, String} => Expansion
        child_exps.each do |c|
          key = {c.owner_ns, c.call_order.not_nil!, c.macro_name}
          return false if child_by_key.has_key?(key)
          child_by_key[key] = c
        end

        matched_children = Set(UInt32).new
        nested_calls.each do |(nested_call, nested_ns)|
          key = {nested_ns, nested_call.order, nested_call.name}
          if child_exp = child_by_key[key]?
            matched_children << child_exp.id
            _, new_nested_real_range, _ = new_span_map.to_source(nested_call.range)
            if nested_call.text_hash == child_exp.call_text_hash
              subtree = collect_subtree(matching, child_exp.id)
              subtree.each { |e| updated_ids << e.id }
              reused_shifts << {subtree, child_exp.call_range, new_nested_real_range}
            else
              nested_node = call_node_in_tree(new_cst, nested_call.range)
              return false unless nested_node
              return false unless prepare_expansion_tree_update(
                                    def_map: def_map,
                                    file: file,
                                    exp: child_exp,
                                    new_call_node: nested_node,
                                    new_call_range: new_nested_real_range,
                                    new_call_text_hash: nested_call.text_hash,
                                    scope_ns: nested_ns,
                                    parent_span_map: new_span_map,
                                    matching: matching,
                                    old_to_new_item: old_to_new_item,
                                    new_text: new_text,
                                    new_line_index: new_line_index,
                                    file_str: file_str,
                                    loader: loader,
                                    prepared_updates: prepared_updates,
                                    reused_shifts: reused_shifts,
                                    updated_ids: updated_ids,
                                  )
            end
          else
            next if Items::Cond.all(nested_call.conditions, @flags) == false
            return false if nested_call.builtin || !lookup_macro_in(def_map, nested_call, nested_ns, file).nil?
          end
        end

        matched_children.size == child_exps.size
      end
    end

    # Shifts recorded expansions in *def_map* for *file* when a non-macro edit
    # preserved the file's full `ItemTree#fingerprint` but moved statement
    # byte offsets. Hook expansions (`inherited`, `included`, `extended`,
    # `method_added`, `finished`) are matched to the declaration that fired
    # them, not only to macro calls and inline macros.
    def self.shift_expansions(
      def_map : DefMap,
      file : FileId,
      old_tree : Items::ItemTree,
      new_tree : Items::ItemTree,
      updated_ids : Set(UInt32)? = nil,
    ) : Nil
      pairs = [] of {TextRange, TextRange}
      collect_statement_pairs(old_tree, new_tree, pairs)
      shift_expansions_with_pairs(def_map, file, pairs, updated_ids)
    end

    def self.shift_expansions_with_pairs(
      def_map : DefMap,
      file : FileId,
      pairs : Array({TextRange, TextRange}),
      updated_ids : Set(UInt32)? = nil,
    ) : Nil
      return if pairs.all? { |old, new| old == new }

      store = def_map.expansions
      store.remap_suppression_ranges(file, pairs)
      # Find all matches before shifting: a macro site can be an item from
      # another expansion that is also about to move.
      shifts = store.expansions.compact_map do |exp|
        next if updated_ids.try(&.includes?(exp.id))
        caller = exp.call_file == file ? best_range_pair(pairs, exp.call_range) : nil
        definition = exp.macro_site.file == file ? best_range_pair(pairs, exp.macro_site.item.range) : nil
        next if caller.nil? && definition.nil?
        {exp, caller, range_delta(definition)}
      end
      shifts.each { |exp, caller, macro_delta| shift_expansion(exp, file, caller, macro_delta) }
    end

    def self.apply_reused_shift(
      exp : Expansion,
      file : FileId,
      old_range : TextRange,
      new_range : TextRange,
      pairs : Array({TextRange, TextRange}),
    ) : Nil
      definition = exp.macro_site.file == file ? best_range_pair(pairs, exp.macro_site.item.range) : nil
      shift_expansion(exp, file, {old_range, new_range}, range_delta(definition))
    end

    private def self.range_delta(pair : {TextRange, TextRange}?) : Int64
      pair ? pair[1].start.to_i64 - pair[0].start.to_i64 : 0_i64
    end

    private def self.shift_expansion(exp : Expansion, file : FileId, caller : {TextRange, TextRange}?, macro_delta : Int64) : Nil
      caller_delta = range_delta(caller)
      caller = nil if caller && caller[0] == caller[1]
      return unless caller || macro_delta != 0
      if caller
        exp.call_range = remap_range(exp.call_range, caller, caller_delta)
        exp.mapped_namespaces.map! do |(f, r, tid)|
          f == file ? {f, remap_range(r, caller, caller_delta), tid} : {f, r, tid}
        end
        exp.root_items.each { |it| shift_item_ranges(it, caller, caller_delta) }
        if exp.macro_name.starts_with?("{%") || exp.macro_name.starts_with?("{{")
          shift_item_ranges(exp.macro_site.item, caller, caller_delta)
        end
      end
      exp.span_map = exp.span_map.shift_by_kind(file, caller_delta, macro_delta, caller)
    end

    # Parallel old/new ranges of every statement a hook or call can hang
    # from: items (including nested children), their mixins, top-level
    # mixins, macro calls, and inline macros.
    protected def self.collect_statement_pairs(
      old_tree : Items::ItemTree,
      new_tree : Items::ItemTree,
      dest : Array({TextRange, TextRange}),
    ) : Nil
      collect_item_pairs(old_tree.items, new_tree.items, dest)
      zip_ranges(old_tree.macro_calls.map(&.range), new_tree.macro_calls.map(&.range), dest)
      zip_ranges(old_tree.inline_macros.map(&.range), new_tree.inline_macros.map(&.range), dest)
      zip_ranges(old_tree.mixins.map(&.range), new_tree.mixins.map(&.range), dest)
    end

    private def self.collect_item_pairs(
      old_items : Array(Items::Item),
      new_items : Array(Items::Item),
      dest : Array({TextRange, TextRange}),
    ) : Nil
      n = Math.min(old_items.size, new_items.size)
      n.times do |i|
        old_it = old_items[i]
        new_it = new_items[i]
        dest << {old_it.range, new_it.range}
        zip_ranges(old_it.mixins.map(&.range), new_it.mixins.map(&.range), dest)
        zip_ranges(old_it.macro_calls.map(&.range), new_it.macro_calls.map(&.range), dest)
        zip_ranges(old_it.inline_macros.map(&.range), new_it.inline_macros.map(&.range), dest)
        collect_item_pairs(old_it.children, new_it.children, dest)
      end
    end

    private def self.zip_ranges(old_rs : Array(TextRange), new_rs : Array(TextRange), dest : Array({TextRange, TextRange})) : Nil
      n = Math.min(old_rs.size, new_rs.size)
      n.times { |i| dest << {old_rs[i], new_rs[i]} }
    end

    # Exact range match wins. Otherwise the smallest old range that covers
    # *target*. Nil when nothing covers it.
    private def self.best_range_pair(pairs : Array({TextRange, TextRange}), target : TextRange) : {TextRange, TextRange}?
      exact = nil.as({TextRange, TextRange}?)
      best = nil.as({TextRange, TextRange}?)
      pairs.each do |pair|
        old_r = pair[0]
        if old_r == target
          exact = pair
          break
        elsif old_r.covers?(target)
          if current = best
            best = pair if old_r.size < current[0].size
          else
            best = pair
          end
        end
      end
      exact || best
    end

    private def self.shift_item_ranges(item : Items::Item, pair : {TextRange, TextRange}, delta : Int64) : Nil
      param_ranges = item.signature.try &.params.map { |p| remap_range(p.range, pair, delta) }
      item.apply_mapped_spans(
        remap_range(item.range, pair, delta),
        remap_range(item.name_range, pair, delta),
        origin: item.origin,
        expansion: item.expansion,
        exact_source: item.exact_source?,
        param_ranges: param_ranges,
      )
      item.children.each { |c| shift_item_ranges(c, pair, delta) }
    end

    private def self.remap_range(range : TextRange, pair : {TextRange, TextRange}, delta : Int64) : TextRange
      range == pair[0] ? pair[1] : shift_range(range, delta)
    end

    private def self.shift_range(range : TextRange, delta : Int64) : TextRange
      s = range.start.to_i64 + delta
      s_u = s < 0 ? 0_u32 : s.to_u32
      e = range.end.to_i64 + delta
      e_u = e < 0 ? 0_u32 : e.to_u32
      TextRange.new(s_u, Math.max(s_u, e_u))
    end

    # -- program-order DFS walk ----------------------------------------------

    private def maybe_yield : Nil
      cb = @on_yield || return
      @yield_ops += 1
      if @yield_interval <= Time::Span::ZERO
        cb.call
        return
      end
      return if (@yield_ops & 7) != 0
      now = Time.instant
      if (ny = @next_yield) && now >= ny
        cb.call
        @next_yield = Time.instant + @yield_interval
      end
    end

    private def walk_file(file : FileId) : Nil
      return unless @visited.add?(file)
      maybe_yield
      tree = @file_tree.call(file) || return
      # `{% skip_file %}` stops only this file. A required file must not
      # leave the flag set for its requirer. Same for per-root fan-out.
      saved_skip = @skip_current_scope
      saved_nested = @root_nested_expansions
      saved_capped = @root_capped_this_root
      @skip_current_scope = false
      @root_nested_expansions = 0
      @root_capped_this_root = false
      begin
        walk_scope(
          file: file,
          ns: DefMap::PROGRAM,
          items: tree.items,
          requires: tree.requires,
          top_mixins: tree.mixins,
          mixins: nil,
          macro_calls: tree.macro_calls,
          inline_macros: tree.inline_macros,
          owner_site: nil,
          depth: 0,
          parent_span_map: nil,
          parent_tree: nil,
          exp: nil,
          raw_ranges: nil,
          item_files: nil,
        )
      ensure
        @skip_current_scope = saved_skip
        @root_nested_expansions = saved_nested
        @root_capped_this_root = saved_capped
      end
    end

    private def walk_scope(
      *,
      file : FileId,
      ns : TypeId,
      items : Array(Items::Item),
      requires : Array(Items::Require)?,
      top_mixins : Array(Items::TopLevelMixin)?,
      mixins : Array(Items::Mixin)?,
      macro_calls : Array(Items::MacroCall),
      inline_macros : Array(Items::InlineMacro),
      owner_site : Site?,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      parent_tree : Syntax::Tree?,
      exp : Expansion?,
      raw_ranges : Hash(UInt64, TextRange)?,
      item_files : Hash(UInt64, FileId)?,
      propagate_skip : Bool = false,
      metadata : CallMetadata? = nil,
      allow_lazy_fallback : Bool = true,
    ) : Nil
      # A skip already set by the caller (an `inherited` hook that ran
      # before this body) stops the body. Clearing happens on the way out
      # of a scope that does not propagate, so a class boundary holds.
      return if @skip_current_scope
      begin
        walk_scope_body(
          file: file,
          ns: ns,
          items: items,
          requires: requires,
          top_mixins: top_mixins,
          mixins: mixins,
          macro_calls: macro_calls,
          inline_macros: inline_macros,
          owner_site: owner_site,
          depth: depth,
          parent_span_map: parent_span_map,
          parent_tree: parent_tree,
          exp: exp,
          raw_ranges: raw_ranges,
          item_files: item_files,
          metadata: metadata,
          allow_lazy_fallback: allow_lazy_fallback,
        )
      ensure
        @skip_current_scope = false unless propagate_skip && @skip_current_scope
      end
    end

    private def walk_scope_body(
      *,
      file : FileId,
      ns : TypeId,
      items : Array(Items::Item),
      requires : Array(Items::Require)?,
      top_mixins : Array(Items::TopLevelMixin)?,
      mixins : Array(Items::Mixin)?,
      macro_calls : Array(Items::MacroCall),
      inline_macros : Array(Items::InlineMacro),
      owner_site : Site?,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      parent_tree : Syntax::Tree?,
      exp : Expansion?,
      raw_ranges : Hash(UInt64, TextRange)?,
      item_files : Hash(UInt64, FileId)?,
      metadata : CallMetadata?,
      allow_lazy_fallback : Bool = true,
    ) : Nil
      r_len = requires ? requires.size : 0
      m_len = top_mixins ? top_mixins.size : 0
      x_len = mixins ? mixins.size : 0
      c_len = macro_calls.size
      il_len = inline_macros.size
      t_len = items.size

      # Fast path: plain declaration list with no requires, mixins, calls, or inline macros.
      if r_len == 0 && m_len == 0 && x_len == 0 && c_len == 0 && il_len == 0
        items.each do |item|
          break if @skip_current_scope
          process_item(item, file, ns, depth, parent_span_map, parent_tree, exp, raw_ranges, item_files, metadata)
        end
        return
      end

      ri = 0
      mi = 0
      xi = 0
      ci = 0
      ili = 0
      ti = 0
      shadowed_builtins : Hash(UInt32, TextRange)? = nil
      # Ranges of `{% if %}` / `{% begin %}` that expanded successfully. Static
      # fallback items inside them are skipped; a failed expansion leaves them.
      evaluated_inline_ranges : Array(TextRange)? = nil

      loop do
        break if @skip_current_scope

        best_ord = UInt32::MAX
        best_kind = 0 # 1=req, 2=top_mixin, 3=type mixin, 5=call, 6=item, 7=inline

        if ri < r_len
          o = requires.not_nil![ri].order
          if o < best_ord || best_kind == 0
            best_ord = o
            best_kind = 1
          end
        end
        if mi < m_len
          o = top_mixins.not_nil![mi].order
          if o < best_ord || best_kind == 0
            best_ord = o
            best_kind = 2
          end
        end
        if xi < x_len
          o = mixins.not_nil![xi].order
          if o < best_ord || best_kind == 0
            best_ord = o
            best_kind = 3
          end
        end
        if ci < c_len
          o = macro_calls[ci].order
          if o < best_ord || best_kind == 0
            best_ord = o
            best_kind = 5
          end
        end
        if ili < il_len
          o = inline_macros[ili].order
          if o < best_ord || best_kind == 0
            best_ord = o
            best_kind = 7
          end
        end
        if ti < t_len
          o = items[ti].order
          if o < best_ord || best_kind == 0
            best_ord = o
            best_kind = 6
          end
        end

        break if best_kind == 0

        case best_kind
        when 1
          req = requires.not_nil![ri]
          ri += 1
          next if range_covered?(evaluated_inline_ranges, req.range)
          process_require(req, file, ns)
        when 2
          m = top_mixins.not_nil![mi]
          mi += 1
          next if range_covered?(evaluated_inline_ranges, m.range)
          process_top_mixin(m, file, ns, parent_span_map, depth, exp.try(&.id))
        when 3
          m = mixins.not_nil![xi]
          xi += 1
          next if range_covered?(evaluated_inline_ranges, m.range)
          next if Items::Cond.all(m.conditions, @flags) == false
          owner = owner_site.not_nil!
          if m.extend
            @def_map.add_extend(ns, m.path, owner)
            run_mixin_hooks("extended", m.path, ns, file, m.range, depth, parent_span_map, exp.try(&.id))
          else
            @def_map.add_include(ns, m.path, owner)
            run_mixin_hooks("included", m.path, ns, file, m.range, depth, parent_span_map, exp.try(&.id))
          end
        when 5
          call = macro_calls[ci]
          ci += 1
          next if range_covered?(evaluated_inline_ranges, call.range)
          if shadowed_range = process_macro_call(call, file, ns, depth, parent_span_map, parent_tree, metadata, exp.try(&.id))
            (shadowed_builtins ||= {} of UInt32 => TextRange)[call.order] = shadowed_range
            @def_map.expansions.record_shadowed_builtin(file, shadowed_range) if parent_span_map.nil?
          end
        when 7
          im = inline_macros[ili]
          ili += 1
          next if range_covered?(evaluated_inline_ranges, im.range)
          # Crystal builds a fresh interpreter for each standalone `{% %}` /
          # `{{ }}`. Vars survive only inside one `{% begin %}` / `{% for %}`,
          # which is a single inline node.
          vars = {} of String => Macros::Value
          if process_inline_macro(im, file, ns, depth, parent_span_map, parent_tree, vars, metadata, exp.try(&.id))
            if im.kind == Items::InlineKind::CondIf || im.kind == Items::InlineKind::Begin
              (evaluated_inline_ranges ||= [] of TextRange) << im.range
              @def_map.expansions.record_suppressed_inline(file, im.range) if parent_span_map.nil?
            end
          elsif allow_lazy_fallback && parent_span_map && parent_tree && exp &&
                (im.kind == Items::InlineKind::CondIf || im.kind == Items::InlineKind::Begin)
            walk_dynamic_inline_fallback(im, file, ns, depth, parent_span_map, parent_tree, exp, metadata)
          end
        when 6
          item = items[ti]
          ti += 1
          check_range = raw_ranges.try(&.[item.object_id]?) || item.range
          shadowed = shadowed_builtins.try(&.[item.order]?)
          if range_covered?(evaluated_inline_ranges, check_range) ||
             (shadowed && item.origin.macro? && shadowed.covers?(check_range))
            item.suppressed = true if exp
            next
          end
          process_item(item, file, ns, depth, parent_span_map, parent_tree, exp, raw_ranges, item_files, metadata)
        end
      end
    end

    private def process_require(req : Items::Require, file : FileId, ns : TypeId) : Nil
      return unless ns == DefMap::PROGRAM
      return if Items::Cond.all(req.conditions, @flags) == false
      path = @file_path.call(file) || return
      @resolve_require.call(req.path, path).each do |target|
        walk_file(target)
      end
    end

    private def process_top_mixin(
      m : Items::TopLevelMixin,
      file : FileId,
      ns : TypeId,
      parent_span_map : Macros::SpanMap?,
      depth : Int32,
      parent_exp_id : UInt32? = nil,
    ) : Nil
      return if Items::Cond.all(m.conditions, @flags) == false
      mapped_file, mapped_range = if psm = parent_span_map
                                    f, r, _ = psm.to_source(m.range)
                                    {f, r}
                                  else
                                    {file, m.range}
                                  end
      origin = parent_span_map ? Items::Origin::Macro : Items::Origin::Source
      site = Site.new(mapped_file, Items::Item.new(Items::ItemKind::Module, m.path, mapped_range, mapped_range, origin: origin))
      if m.extend
        @def_map.add_extend(ns, m.path, site)
        run_mixin_hooks("extended", m.path, ns, file, m.range, depth, parent_span_map, parent_exp_id)
      else
        @def_map.add_include(ns, m.path, site)
        run_mixin_hooks("included", m.path, ns, file, m.range, depth, parent_span_map, parent_exp_id)
      end
    end

    private def process_item(
      item : Items::Item,
      file : FileId,
      ns : TypeId,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      parent_tree : Syntax::Tree?,
      exp : Expansion?,
      raw_ranges : Hash(UInt64, TextRange)?,
      item_files : Hash(UInt64, FileId)?,
      metadata : CallMetadata?,
    ) : Nil
      return if Items::Cond.all(item.conditions, @flags) == false
      metadata.try &.apply(item)

      item_file = item_files.try(&.[item.object_id]?) || file
      if item.kind.namespace? || item.kind.alias? || item.kind.type_def?
        target = @def_map.declare_namespace(item_file, item, ns)
        # `inherited` runs only when this class or struct is first declared. A later
        # `macro inherited`, or a reopening after that hook exists, does not
        # fire: Crystal runs the hook from `created_new_type` only.
        first_decl = @def_map[target].sites.size == 1
        if (item.kind.class? || item.kind.struct?) && first_decl && !@types_with_inherited.empty?
          fire_inherited_hooks(target, item, file, depth, parent_span_map, raw_ranges, exp.try(&.id))
        end
        if exp && parent_span_map && raw_ranges && item.kind.namespace?
          if raw_range = raw_ranges[item.object_id]?
            record_mapped_namespaces(exp, target, item, raw_range, parent_span_map, raw_ranges)
            @def_map.positions_changed
          end
        end
        site = Site.new(item_file, item)
        walk_scope(
          file: file,
          ns: target,
          items: item.children,
          requires: nil,
          top_mixins: nil,
          mixins: item.mixins,
          macro_calls: item.macro_calls,
          inline_macros: item.inline_macros,
          owner_site: site,
          depth: depth,
          parent_span_map: parent_span_map,
          parent_tree: parent_tree,
          exp: exp,
          raw_ranges: raw_ranges,
          item_files: item_files,
        )
      else
        @def_map.add_member(ns, item_file, item)
        if item.kind.macro?
          register_hook_macro(item, item_file, ns)
          @known_macro_names << item.name
          if BUILTIN_NAMES.includes?(item.name) && shadows_builtin?(item.name, Site.new(item_file, item), ns)
            @shadowed_builtins << item.name
          end
        end
        run_method_added_hooks(item, item_file, ns, file, depth, parent_span_map, parent_tree, raw_ranges, exp.try(&.id))
      end
    end

    private def record_mapped_namespaces(
      exp : Expansion,
      target : TypeId,
      item : Items::Item,
      raw_range : TextRange,
      span_map : Macros::SpanMap,
      raw_ranges : Hash(UInt64, TextRange),
    ) : Nil
      child_ns_ranges = item.children.compact_map do |c|
        raw_ranges[c.object_id]? if c.kind.namespace?
      end
      span_map.yield_exact_segments(within: raw_range).each do |seg|
        seg_out = TextRange.new(seg.out_start, seg.out_end)
        next if child_ns_ranges.any? { |cr| cr.covers?(seg_out) }
        exp.mapped_namespaces << {seg.file, TextRange.new(seg.src_start, seg.src_end), target}
      end
    end

    # Returns `call.range` when a `builtin` call was replaced by real macro
    # expansion (either via `prefer_real_expansion?` or a user-defined
    # shadow), signalling `walk_scope` to skip its pre-lowered built-in items.
    private def process_macro_call(
      call : Items::MacroCall,
      file : FileId,
      ns : TypeId,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      parent_tree : Syntax::Tree?,
      metadata : CallMetadata?,
      parent_exp_id : UInt32? = nil,
    ) : TextRange?
      return nil if Items::Cond.all(call.conditions, @flags) == false
      prefer_real = call.builtin && prefer_real_expansion?(call)
      return nil if call.builtin && !prefer_real && !@shadowed_builtins.includes?(call.name)
      return nil unless @known_macro_names.includes?(call.name)

      real_call_file = if psm = parent_span_map
                         psm.to_source(call.range)[0]
                       else
                         file
                       end

      found = lookup_macro(call, ns, real_call_file) || return nil
      macro_site, macro_owner, eval_scope = found

      if call.builtin
        if prefer_real
          return nil unless non_empty_macro_body?(macro_site) || shadows_builtin?(call.name, macro_site, macro_owner)
        else
          return nil unless shadows_builtin?(call.name, macro_site, macro_owner)
        end
        return expand_macro_call(call, macro_site, ns, eval_scope, file, depth, parent_span_map, parent_tree, metadata, parent_exp_id) ? call.range : nil
      end

      expand_macro_call(call, macro_site, ns, eval_scope, file, depth, parent_span_map, parent_tree, metadata, parent_exp_id)
      nil
    end

    private def prefer_real_expansion?(call : Items::MacroCall) : Bool
      return false if call.name == "forward_missing_to"
      call.name == "record" || BANG_ACCESSOR_NAMES.includes?(call.name) || call.has_block
    end

    private def non_empty_macro_body?(macro_site : Site) : Bool
      macro_node = load_macro_def(macro_site) || return false
      body = macro_node.field(Syntax::Field::Body) || return false
      !body.text.strip.empty?
    end

    # -- macro lookup, visibility, arity, and built-in shadowing ---------------

    # A nearer `def self.foo` or a private explicit-receiver match stops the
    # whole lookup (`Type#lookup_macro` / `DefInMacroLookup`). Distinct from
    # "no macro on this type".
    private struct MacroLookupStop
    end

    # `{macro site, owner of the macro, eval scope}`. Qualified calls
    # evaluate in the receiver type (`Sub` for `Sub.build`) and install
    # into *ns*. Receiverless calls evaluate and install in *ns*.
    private def lookup_macro(call : Items::MacroCall, ns : TypeId, call_file : FileId) : {Site, TypeId, TypeId}?
      lookup_macro_in(@def_map, call, ns, call_file)
    end

    private def lookup_macro_in(def_map : DefMap, call : Items::MacroCall, ns : TypeId, call_file : FileId) : {Site, TypeId, TypeId}?
      if recv = call.receiver
        target = DeclHost.resolve_type(def_map, recv, ns) || return nil
        found = search_type_macros_in(def_map, call, ancestors_with_object_in(def_map, target), call_file, explicit: true, eval_scope: target)
        return nil if found.is_a?(MacroLookupStop)
        return found
      end

      cur = ns.as(TypeId?)
      while c = cur
        found = search_type_macros_in(def_map, call, ancestors_with_object_in(def_map, c), call_file, explicit: false, eval_scope: ns)
        return nil if found.is_a?(MacroLookupStop)
        return found if found
        cur = def_map[c].namespace
      end
      nil
    end

    # First matching overload in Crystal's slot order. A later macro with
    # the same signature replaces the earlier one in its original slot
    # (`Macro#overrides?`); it does not jump to the front.
    private def search_type_macros_in(
      def_map : DefMap,
      call : Items::MacroCall,
      ancs : Array(TypeId),
      call_file : FileId,
      *,
      explicit : Bool,
      eval_scope : TypeId,
    ) : {Site, TypeId, TypeId} | MacroLookupStop | Nil
      ancs.each do |anc|
        if sites = def_map[anc].members[call.name]?
          if !explicit && anc == DefMap::PROGRAM
            public_sites = sites.reject(&.item.visibility.private?)
            if site = effective_macros(public_sites).find { |s| arity_matches?(s.item, call) }
              return {site, anc, eval_scope}
            end
            private_sites = sites.select { |s| s.item.visibility.private? && s.file == call_file }
            if site = effective_macros(private_sites).find { |s| arity_matches?(s.item, call) }
              return {site, anc, eval_scope}
            end
          else
            effective_macros(sites).each do |site|
              next unless arity_matches?(site.item, call)
              return MacroLookupStop.new if explicit && site.item.visibility.private?
              return {site, anc, eval_scope}
            end
          end
        end
        # `def self.name` on this type stops the climb even when its arity
        # does not match. Instance `def name` does not: class-body and
        # `Foo.foo` lookup run on the metaclass.
        return MacroLookupStop.new if class_def_stops_macro_in?(def_map, anc, call.name)
      end
      nil
    end

    private def class_def_stops_macro_in?(def_map : DefMap, anc : TypeId, name : String) : Bool
      sites = def_map[anc].members["self.#{name}"]?
      !!sites.try(&.any?(&.item.kind.def?))
    end

    private def effective_macros(sites : Array(Site)) : Array(Site)
      effective = [] of Site
      keys = [] of MacroSigKey?
      sites.each do |site|
        next unless site.item.kind.macro?
        key = site.item.signature.try { |sig| macro_sig_key(sig) }
        if key && (idx = keys.index { |ex| ex.try { |e| key.overrides?(e) } })
          effective[idx] = site
          keys[idx] = key
        else
          effective << site
          keys << key
        end
      end
      effective
    end

    # Crystal's `Macro#overrides?`: same arity, splat index, and double-splat
    # presence. Defaults, `&block`, and parameter names before the splat do
    # not split the slot. Required names after the splat do.
    private struct MacroSigKey
      getter args_size : Int32
      getter splat_index : Int32?
      getter? double_splat : Bool
      getter required_named : Array(String)?

      def initialize(@args_size : Int32, @splat_index : Int32?, @double_splat : Bool, @required_named : Array(String)?)
      end

      def overrides?(other : MacroSigKey) : Bool
        return false if args_size != other.args_size || splat_index != other.splat_index || double_splat? != other.double_splat?
        mine = required_named
        theirs = other.required_named
        return true if mine.nil? && theirs.nil?
        return false if mine.nil? || theirs.nil?
        mine == theirs
      end
    end

    private def macro_sig_key(sig : Items::Signature) : MacroSigKey
      args_size = 0
      splat_index = nil.as(Int32?)
      double_splat = false
      saw_splat = false
      after = [] of {String, Bool}
      sig.params.each do |p|
        case p.kind
        when .block?
          next
        when .double_splat?
          double_splat = true
        when .splat?
          splat_index = args_size
          args_size += 1
          saw_splat = true
        else
          after << {(p.call_name || ""), !p.default.nil?} if saw_splat
          args_size += 1
        end
      end
      required = if splat_index && splat_index != args_size - 1
                   after.reject(&.[1]).map(&.[0]).sort
                 end
      MacroSigKey.new(args_size, splat_index, double_splat, required)
    end

    private def ancestors_with_object(id : TypeId) : Array(TypeId)
      ancestors_with_object_in(@def_map, id)
    end

    private def ancestors_with_object_in(def_map : DefMap, id : TypeId) : Array(TypeId)
      ancs = def_map.ancestors(id)
      kind = def_map[id].kind
      if (kind.module? || kind.program?) && (obj = def_map.program.types["Object"]?) && !ancs.includes?(obj)
        ancs = ancs + [obj]
      end
      ancs
    end

    private def shadows_builtin?(name : String, macro_site : Site, macro_owner : TypeId) : Bool
      builtin_owner = name == "record" ? (macro_owner == DefMap::PROGRAM) : (@def_map[macro_owner].full_name == "Object")
      return true unless builtin_owner
      return false if @stdlib_file.call(macro_site.file)
      # Fake-prelude fixtures (`spec/features/hover_spec.cr` `MACRO_APP`,
      # `spec/features/completion_spec.cr`) put an empty `macro property` /
      # `macro getter` on `Object` inside the app source, not in a prelude
      # or stdlib path, so a prelude-file check cannot tell them from a
      # user stub. An empty body is the only signal those fixtures give.
      # A non-empty body, and any macro that is not this Object/PROGRAM
      # builtin, still shadows built-in.
      non_empty_macro_body?(macro_site)
    end

    # Arity pre-filter mirroring `Macros::Interpreter#bind`.
    # `&block` parameters are always optional and ignored for rejection.
    private def arity_matches?(macro_item : Items::Item, call : Items::MacroCall) : Bool
      sig = macro_item.signature || return true
      if sig.params.any? { |p| p.kind.splat? && call.named_keys.any? { |key| key == p.name || key == p.call_name } }
        return false
      end
      return true if call.has_splat || call.has_double_splat

      pre_splat = [] of Items::Param
      post_splat = [] of Items::Param
      saw_splat = false
      splat_named = false
      has_double_splat = false

      sig.params.each do |p|
        case p.kind
        when .block?
          next
        when .splat?
          saw_splat = true
          splat_named = !p.name.nil?
        when .double_splat?
          has_double_splat = true
        when .positional?
          saw_splat ? (post_splat << p) : (pre_splat << p)
        end
      end

      return false if !splat_named && call.pos_count > pre_splat.size

      bound_pos = Math.min(call.pos_count, pre_splat.size)
      remaining = call.named_keys.dup

      # `m(1, x: 2)` names a parameter that the positional arg already bound.
      # Crystal rejects that even when `**opts` is present (`Macro#matches?`).
      bound_pos.times do |i|
        cname = pre_splat[i].call_name
        return false if cname && remaining.includes?(cname)
      end

      (bound_pos...pre_splat.size).each do |i|
        p = pre_splat[i]
        cname = p.call_name
        if cname && (idx = remaining.index(cname))
          remaining.delete_at(idx)
        elsif p.default.nil?
          return false
        end
      end

      post_splat.each do |p|
        cname = p.call_name
        if cname && (idx = remaining.index(cname))
          remaining.delete_at(idx)
        elsif p.default.nil?
          return false
        end
      end

      return false if !remaining.empty? && !has_double_splat
      true
    end

    # -- expansion execution & span mapping ----------------------------------

    private def deadline_exceeded? : Bool
      if d = @deadline
        Time.instant > d
      else
        false
      end
    end

    private def finished_budget_exhausted? : Bool
      if deadline_exceeded?
        @timed_out = true
        @expansions_capped = true
        return true
      end
      if @max_expansion_bytes > 0 && @expansion_bytes >= @max_expansion_bytes
        @bytes_capped = true
        @expansions_capped = true
        return true
      end
      @max_finished_expansions > 0 && @finished_expansions >= @max_finished_expansions
    end

    # True when a build cap, per-root fan-out cap, or nesting limit stops this
    # expansion. `capped` is set only by build-wide caps (main-walk count,
    # total bytes, or timeout); depth and per-root fan-out stops isolate the
    # offending call without halting the rest of the workspace.
    private def expansion_budget_exhausted?(depth : Int32, name : String, file : FileId) : Bool
      if deadline_exceeded?
        @timed_out = true
        @expansions_capped = true
        @hooks_capped = true if @in_finished_hooks
        return true
      end
      if @max_expansion_bytes > 0 && @expansion_bytes >= @max_expansion_bytes
        @bytes_capped = true
        @expansions_capped = true
        @hooks_capped = true if @in_finished_hooks
        return true
      end
      if @in_finished_hooks
        if @max_finished_expansions > 0 && @finished_expansions >= @max_finished_expansions
          @hooks_capped = true
          return true
        end
      else
        if @max_expansions > 0 && @main_expansions >= @max_expansions
          @expansions_capped = true
          return true
        end
      end
      return true if depth >= MAX_DEPTH
      if depth > 0 && @max_nested_per_root > 0 && @root_nested_expansions >= @max_nested_per_root
        @root_capped = true
        unless @root_capped_this_root
          @root_capped_this_root = true
          path = @file_path.call(file) || file.to_s
          Log.warn { "def map: root fan-out cap (#{@max_nested_per_root}) reached while expanding #{name} in #{path}" }
        end
        return true
      end
      false
    end

    private def with_root_budget(depth : Int32, &)
      if depth == 0
        saved_nested = @root_nested_expansions
        saved_capped = @root_capped_this_root
        @root_nested_expansions = 0
        @root_capped_this_root = false
        begin
          yield
        ensure
          @root_nested_expansions = saved_nested
          @root_capped_this_root = saved_capped
        end
      else
        @root_nested_expansions += 1
        yield
      end
    end

    private def record_stored_expansion(bytes : Int32) : Nil
      @stored_expansions += 1
      @expansion_count += 1
      @expansion_bytes += bytes
      if @in_finished_hooks
        @finished_expansions += 1
      else
        @main_expansions += 1
      end
    end

    private def expand_macro_call(
      call : Items::MacroCall,
      macro_site : Site,
      ns : TypeId,
      eval_scope : TypeId,
      call_file : FileId,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      parent_tree : Syntax::Tree?,
      metadata : CallMetadata?,
      parent_exp_id : UInt32? = nil,
    ) : Bool
      maybe_yield
      return false if expansion_budget_exhausted?(depth, call.name, call_file)

      with_root_budget(depth) do
        real_call_file, real_call_range = if psm = parent_span_map
                                            f, r, _ = psm.to_source(call.range)
                                            {f, r}
                                          else
                                            {call_file, call.range}
                                          end

        text : String? = nil
        composed_span_map : Macros::SpanMap? = nil
        raw_fingerprint : UInt64 = 0_u64
        reads : Array(HostRead)? = nil
        cache_key : ExpansionCache::Key? = nil
        skipped_file = false
        cached_reads : Array(HostRead)? = nil
        cached_tree : Items::ItemTree? = nil
        decl_host : DeclHost? = nil
        caller_host : DeclHost? = nil

        persistable = macro_site.item.expansion.nil?
        if depth == 0 && (cache = @cache)
          if mfp = macro_body_fingerprint(macro_site)
            scope_name = eval_scope == ns ? @def_map[eval_scope].full_name : "#{@def_map[eval_scope].full_name}@#{@def_map[ns].full_name}"
            cache_key = ExpansionCache::Key.new(
              macro_file: macro_site.file,
              macro_range: macro_site.item.range,
              macro_fingerprint: mfp,
              call_file: real_call_file,
              call_range: real_call_range,
              call_text_hash: call.text_hash,
              scope_full_name: scope_name,
              owner_kind: cache_owner_kind(ns),
            )
            if hit = lookup_cached_expansion(cache, cache_key, persistable: persistable)
              if hit.failed
                record_method_reflection_reads(hit.reads)
                record_failure("call_cached_failure", "cached failure", call.name, macro_site.file, real_call_file, real_call_range, depth)
                return false
              end
              text = hit.text
              composed_span_map = hit.span_map
              raw_fingerprint = hit.raw_fingerprint
              skipped_file = hit.skipped_file
              cached_reads = hit.reads
              cached_tree = hit.raw_tree
            end
          end
        end

        if text.nil? || composed_span_map.nil?
          macro_def = load_macro_def(macro_site) || return false
          call_node = if pt = parent_tree
                        call_node_in_tree(pt, call.range)
                      else
                        parse_call_at(call_file, call.range)
                      end
          return false unless call_node

          decl_host = DeclHost.new(
            @def_map,
            eval_scope,
            real_call_file,
            flags: @flags,
            crystal_version: @crystal_version,
            node_loader: @node_loader,
            file_path: @file_path,
          )
          if eval_scope != ns && call_node.text.includes?("{{")
            caller_host = DeclHost.new(
              @def_map,
              ns,
              real_call_file,
              flags: @flags,
              crystal_version: @crystal_version,
              node_loader: @node_loader,
              file_path: @file_path,
            )
          end
          file_str = @file_path.call(real_call_file) || ""
          call_file_arg = parent_span_map ? VIRTUAL_FILE_ID : call_file
          macro_file_arg = macro_site.item.expansion ? VIRTUAL_FILE_ID : macro_site.file

          res = Macros::Expander.new(decl_host, step_limit: STEP_LIMIT, max_output: MAX_OUTPUT, stdout_io: @stdout_io)
            .expand_with_spans(macro_def, call_node, file_str, call_file_arg, macro_file_arg, caller_host: caller_host)
          all_reads = DeclHost.dedupe_reads(caller_host ? (caller_host.reads + decl_host.reads) : decl_host.reads)
          unless res.ok?
            record_method_reflection_reads(all_reads)
            record_failure("call_eval", res.failure.try(&.message), call.name, macro_site.file, real_call_file, real_call_range, depth)
            if depth == 0 && cache_key && (cache = @cache)
              cache.store(cache_key, ExpansionCache::Entry.new(nil, nil, 0_u64, all_reads, failed: true))
            end
            return false
          end

          text = res.text.not_nil!
          span_map = res.span_map.not_nil!
          span_map = retag_synthesized_macro(span_map, macro_site)
          composed_span_map = parent_span_map ? parent_span_map.compose(span_map, VIRTUAL_FILE_ID) : span_map
          reads = all_reads
          skipped_file = res.skipped_file?
        end

        record_method_reflection_reads(reads || cached_reads)
        lowered = lowered_expansion(text.not_nil!, ns, cached_tree)
        unless lowered
          record_failure("call_invalid_syntax", "invalid expansion syntax", call.name, macro_site.file, real_call_file, real_call_range, depth, text)
          if depth == 0 && cache_key && reads && (cache = @cache)
            cache.store(cache_key, ExpansionCache::Entry.new(nil, nil, 0_u64, reads, failed: true))
          end
          return false
        end
        child_tree, exp_tree_cst, wrap_lib = lowered
        exp_tree_owned = exp_tree_cst
        begin
          raw_fingerprint = child_tree.fingerprint

          mutated_constants = false
          if ch = caller_host
            begin
              mutated_constants = ch.commit_constants(@pinned_tree_ids)
            rescue ex : Macros::Failed
              record_failure("call_const_commit", ex.message, call.name, macro_site.file, real_call_file, real_call_range, depth)
              return false
            end
          end
          if dh = decl_host
            begin
              mutated_constants = dh.commit_constants(@pinned_tree_ids) || mutated_constants
            rescue ex : Macros::Failed
              record_failure("call_const_commit", ex.message, call.name, macro_site.file, real_call_file, real_call_range, depth)
              return false
            end
          end

          if !mutated_constants && depth == 0 && cache_key && reads && (cache = @cache)
            store_cached_expansion(
              cache,
              cache_key,
              ExpansionCache::Entry.new(
                text, composed_span_map, raw_fingerprint, reads,
                skipped_file: skipped_file, raw_tree: child_tree.deep_clone,
              ),
              persistable: persistable,
            )
          end

          exp_reads = reads || cached_reads || [] of HostRead
          exp = @def_map.expansions.add(
            real_call_file,
            real_call_range,
            call.name,
            macro_site,
            text,
            composed_span_map,
            [] of Items::Item,
            raw_fingerprint,
            reads: exp_reads,
            skipped_file: skipped_file,
            eval_scope: eval_scope,
            owner_ns: ns,
            mutates_constants: mutated_constants,
            raw_structural_fingerprint: child_tree.structural_fingerprint,
            parent_id: parent_exp_id,
            call_text_hash: call.text_hash,
            call_order: call.order,
            wrap_lib: wrap_lib,
          )
          record_stored_expansion(text.bytesize)

          raw_ranges = {} of UInt64 => TextRange
          item_files = {} of UInt64 => FileId
          child_tree.items.each do |it|
            map_item_spans(it, composed_span_map, exp.id, raw_ranges, item_files)
          end
          exp.root_items.concat(child_tree.items)

          walk_scope(
            file: real_call_file,
            ns: ns,
            items: child_tree.items,
            requires: child_tree.requires,
            top_mixins: child_tree.mixins,
            mixins: nil,
            macro_calls: child_tree.macro_calls,
            inline_macros: child_tree.inline_macros,
            owner_site: nil,
            depth: depth + 1,
            parent_span_map: composed_span_map,
            parent_tree: exp_tree_cst,
            exp: exp,
            raw_ranges: raw_ranges,
            item_files: item_files,
            propagate_skip: true,
            metadata: metadata_for_call(metadata, call.visibility, call.doc, call.annotations),
          )
          if (tree = exp_tree_owned) && defines_macro?(child_tree)
            exp_tree_owned = nil if @def_map.expansions.seed_tree(exp.id, tree)
          end
          @skip_current_scope = true if skipped_file
          true
        ensure
          if tree = exp_tree_owned
            tree.dispose unless @pinned_tree_ids.includes?(tree.object_id)
          end
        end
      end
    end

    private def metadata_for_call(parent : CallMetadata?, visibility : Items::Visibility, doc : String?, annotations : Array(String)) : CallMetadata?
      return parent.forward(visibility, doc, annotations) if parent
      return nil if visibility.public? && doc.nil? && annotations.empty?
      CallMetadata.new(visibility, doc, annotations)
    end

    private def lookup_cached_expansion(
      cache : ExpansionCache,
      key : ExpansionCache::Key,
      *,
      persistable : Bool,
    ) : ExpansionCache::Entry?
      return nil if @stdout_io
      if persistable && (probe = @persistent_lookup)
        validator = ->(reads : Array(HostRead)) { DeclHost.validate_reads?(reads, @def_map, @flags, @crystal_version, @node_loader) }
        cache.lookup(key, @def_map, @flags, @crystal_version, @node_loader) do
          probe.call(key, validator)
        end
      else
        cache.lookup(key, @def_map, @flags, @crystal_version, @node_loader)
      end
    end

    private def store_cached_expansion(
      cache : ExpansionCache,
      key : ExpansionCache::Key,
      entry : ExpansionCache::Entry,
      *,
      persistable : Bool,
    ) : Nil
      cache.store(key, entry)
      if persistable && !entry.failed && (recorder = @persistent_record)
        if persistable_reads?(entry.reads)
          recorder.call(key, entry)
        end
      end
    end

    private def persistable_reads?(reads : Array(HostRead)) : Bool
      reads.all? { |r| r.is_a?(FlagRead) || r.is_a?(VersionRead) }
    end

    # `0xFF` is not an `ItemKind` value. Top-level and alias scopes lower
    # with no owner kind.
    private def cache_owner_kind(ns : TypeId) : UInt8
      owner_kind_for(@def_map, ns).try(&.value.to_u8) || 0xFF_u8
    end

    # Nested macro calls and inline macros look up their nodes in the
    # expansion CST. `method_added` does not: with `parent_tree` nil it
    # uses `load_site_node`, which reads `ExpansionStore#node_at`.
    private def expansion_needs_parent_tree?(tree : Items::ItemTree) : Bool
      return true unless tree.macro_calls.empty? && tree.inline_macros.empty?
      tree.each_item do |item|
        return true unless item.macro_calls.empty? && item.inline_macros.empty?
      end
      false
    end

    # A cache hit clones the stored raw tree. The CST is parsed only when
    # a nested call or inline macro needs a parent tree. A miss parses once
    # and lowers that CST. Inside a `lib` namespace, wraps the text in a
    # synthetic `lib` block so `fun`/`type`/`struct`/`union`/`$var` parse
    # cleanly and unshifts all ranges back to 0-based expansion offsets.
    private def lowered_expansion(
      text : String,
      ns : TypeId,
      cached : Items::ItemTree?,
    ) : {Items::ItemTree, Syntax::Tree?, Bool}?
      owner_kind = owner_kind_for(@def_map, ns)
      wrap_lib = owner_kind.try(&.lib?) || false
      parse_src = wrap_lib ? "#{LIB_WRAP_PREFIX}#{text}#{LIB_WRAP_SUFFIX}" : text
      if cached
        child = cached.deep_clone
        if expansion_needs_parent_tree?(child)
          cst = Syntax::Parser.parse(parse_src)
          if cst.has_error?
            cst.dispose
            return nil
          end
          {child, cst, wrap_lib}
        else
          {child, nil, wrap_lib}
        end
      else
        cst = Syntax::Parser.parse(parse_src)
        if cst.has_error?
          cst.dispose
          return nil
        end
        if wrap_lib
          unwrapped = unwrap_lib_tree(Items::Lower.lower(cst, skip_dynamic_fallback: true))
          unless unwrapped
            cst.dispose
            return nil
          end
          {unwrapped, cst, true}
        else
          {Items::Lower.lower(cst, owner_kind, skip_dynamic_fallback: true), cst, false}
        end
      end
    end

    # Lazily lowers and walks the static fallback body of a failed dynamic
    # `{% if %}` / `{% begin %}` inside a macro expansion whose fallback was
    # skipped during `lowered_expansion`.
    private def walk_dynamic_inline_fallback(
      im : Items::InlineMacro,
      file : FileId,
      ns : TypeId,
      depth : Int32,
      parent_span_map : Macros::SpanMap,
      parent_tree : Syntax::Tree,
      exp : Expansion,
      metadata : CallMetadata?,
    ) : Nil
      node = node_in_tree(parent_tree, im.range) || return
      fallback = Items::Lower.lower_inline_fallback(
        parent_tree,
        node,
        owner_kind_for(@def_map, ns),
        im.visibility,
        im.conditions,
        im.annotations,
      )
      if exp.wrap_lib?
        fallback = Items::ItemTree.new(
          fallback.items.map { |it| unshift_item(it, LIB_WRAP_OFFSET) },
          fallback.requires.map { |r| r.copy_with(range: unshift_range(r.range, LIB_WRAP_OFFSET)) },
          fallback.recovered,
          fallback.mixins.map { |m| m.copy_with(range: unshift_range(m.range, LIB_WRAP_OFFSET)) },
          fallback.macro_calls.map { |c| unshift_macro_call(c, LIB_WRAP_OFFSET) },
          fallback.inline_macros.map { |x| x.copy_with(range: unshift_range(x.range, LIB_WRAP_OFFSET)) },
        )
      end
      return if fallback.items.empty? && fallback.requires.empty? && fallback.mixins.empty? &&
                fallback.macro_calls.empty? && fallback.inline_macros.empty?

      raw_ranges = {} of UInt64 => TextRange
      item_files = {} of UInt64 => FileId
      fallback.items.each do |it|
        map_item_spans(it, parent_span_map, exp.id, raw_ranges, item_files)
      end
      exp.root_items.concat(fallback.items)

      walk_scope(
        file: file,
        ns: ns,
        items: fallback.items,
        requires: fallback.requires,
        top_mixins: fallback.mixins,
        mixins: nil,
        macro_calls: fallback.macro_calls,
        inline_macros: fallback.inline_macros,
        owner_site: nil,
        depth: depth,
        parent_span_map: parent_span_map,
        parent_tree: parent_tree,
        exp: exp,
        raw_ranges: raw_ranges,
        item_files: item_files,
        propagate_skip: true,
        metadata: metadata,
        allow_lazy_fallback: false,
      )
    end

    private def unwrap_lib_tree(tree : Items::ItemTree) : Items::ItemTree?
      lib_item = tree.items.first?
      return nil unless lib_item && lib_item.kind.lib? && tree.items.size == 1
      items = lib_item.children.map { |it| unshift_item(it, LIB_WRAP_OFFSET) }
      reqs = tree.requires.map { |r| r.copy_with(range: unshift_range(r.range, LIB_WRAP_OFFSET)) }
      mixins = tree.mixins.map { |m| m.copy_with(range: unshift_range(m.range, LIB_WRAP_OFFSET)) }
      calls = lib_item.macro_calls.map { |c| unshift_macro_call(c, LIB_WRAP_OFFSET) }
      inlines = lib_item.inline_macros.map { |im| im.copy_with(range: unshift_range(im.range, LIB_WRAP_OFFSET)) }
      Items::ItemTree.new(items, reqs, tree.recovered, mixins, calls, inlines)
    end

    private def unshift_range(range : TextRange, offset : UInt32) : TextRange
      s = range.start >= offset ? range.start - offset : 0_u32
      e = range.end >= offset ? range.end - offset : 0_u32
      TextRange.new(s, e)
    end

    private def unshift_macro_call(call : Items::MacroCall, offset : UInt32) : Items::MacroCall
      call.copy_with(
        range: unshift_range(call.range, offset),
        name_range: unshift_range(call.name_range, offset),
        block_range: call.block_range.try { |br| unshift_range(br, offset) },
      )
    end

    private def unshift_item(item : Items::Item, offset : UInt32) : Items::Item
      param_ranges = item.signature.try(&.params.map { |p| unshift_range(p.range, offset) })
      item.apply_mapped_spans(
        unshift_range(item.range, offset),
        unshift_range(item.name_range, offset),
        origin: item.origin,
        param_ranges: param_ranges,
      )
      item.mixins.map! { |m| m.copy_with(range: unshift_range(m.range, offset)) }
      item.macro_calls.map! { |c| unshift_macro_call(c, offset) }
      item.inline_macros.map! { |im| im.copy_with(range: unshift_range(im.range, offset)) }
      item.children.each { |child| unshift_item(child, offset) }
      item
    end

    # `Program` and aliases install declarations at file scope: no ivars.
    private def owner_kind_for(def_map : DefMap, ns : TypeId) : Items::ItemKind?
      case def_map[ns].kind
      when .class?      then Items::ItemKind::Class
      when .struct?     then Items::ItemKind::Struct
      when .module?     then Items::ItemKind::Module
      when .enum?       then Items::ItemKind::Enum
      when .lib?        then Items::ItemKind::Lib
      when .c_struct?   then Items::ItemKind::CStruct
      when .c_union?    then Items::ItemKind::CUnion
      when .annotation? then Items::ItemKind::Annotation
      else                   nil
      end
    end

    private def range_covered?(ranges : Array(TextRange)?, range : TextRange) : Bool
      return false unless ranges
      ranges.any? { |r| r.covers?(range) }
    end

    private def inline_label(kind : Items::InlineKind) : String
      case kind
      when .for?        then "{% for %}"
      when .expression? then "{{ ... }}"
      when .statement?  then "{% ... %}"
      when .cond_if?    then "{% if %}"
      when .begin?      then "{% begin %}"
      else                   "{% ... %}"
      end
    end

    private def register_hook_macro(item : Items::Item, item_file : FileId, ns : TypeId) : Nil
      return if item.signature.try(&.receiver)
      case item.name
      when "inherited"
        @types_with_inherited << ns
      when "included"
        @types_with_included << ns
      when "extended"
        @types_with_extended << ns
      when "method_added"
        @types_with_method_added << ns
      when "finished"
        @finished_hooks << {Site.new(item_file, item), ns}
      end
    end

    # Immediate superclass first, then each ancestor, before the subclass body.
    # `@inherited_fired` stops a reopening of the same subclass from running again.
    private def fire_inherited_hooks(
      target : TypeId,
      item : Items::Item,
      file : FileId,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      raw_ranges : Hash(UInt64, TextRange)?,
      parent_exp_id : UInt32? = nil,
    ) : Nil
      trigger_range = raw_ranges.try(&.[item.object_id]?) || item.range
      cur = @def_map.superclass(target)
      seen = Set{target}
      while c = cur
        break unless seen.add?(c)
        if @types_with_inherited.includes?(c) && @inherited_fired.add?({target, c})
          hooks = (@def_map[c].members["inherited"]? || [] of Site).select(&.item.kind.macro?)
          hooks.each do |hook_site|
            expand_hook("inherited", hook_site, nil, target, file, trigger_range, depth, parent_span_map, parent_exp_id: parent_exp_id)
          end
        end
        cur = @def_map.superclass(c)
      end
    end

    private def run_mixin_hooks(
      hook_name : String,
      mod_path : String,
      ns : TypeId,
      file : FileId,
      trigger_range : TextRange,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      parent_exp_id : UInt32? = nil,
    ) : Nil
      set = hook_name == "included" ? @types_with_included : @types_with_extended
      return if set.empty?
      mod_id = DeclHost.resolve_type(@def_map, mod_path, ns) || return
      return unless set.includes?(mod_id)
      hooks = (@def_map[mod_id].members[hook_name]? || [] of Site).select(&.item.kind.macro?)
      hooks.each do |hook_site|
        expand_hook(hook_name, hook_site, nil, ns, file, trigger_range, depth, parent_span_map, parent_exp_id: parent_exp_id)
      end
    end

    private def run_method_added_hooks(
      item : Items::Item,
      item_file : FileId,
      ns : TypeId,
      file : FileId,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      parent_tree : Syntax::Tree?,
      raw_ranges : Hash(UInt64, TextRange)?,
      parent_exp_id : UInt32? = nil,
    ) : Nil
      return unless item.kind.def? && item.signature.try(&.receiver).nil? && @types_with_method_added.includes?(ns)
      return if @method_added_running

      raw = raw_ranges.try(&.[item.object_id]?) || item.range
      def_node = if pt = parent_tree
                   node_in_tree(pt, raw)
                 end
      def_node ||= load_site_node(@def_map, Site.new(item_file, item))
      # Range-only parses drop preceding annotations. A full-file node keeps them
      # so `method.annotation` sees `@[Mark]` siblings.
      if def_node && parent_tree.nil? && !item.annotations.empty? && !annotation_sibling?(def_node)
        def_node = full_file_node(item_file, item.range) || def_node
      end
      return unless def_node && (def_node.kind.method_def? || def_node.kind.abstract_method_def?)

      @def_map.record_reflected_def(Site.new(item_file, item), def_node)
      def_val = Macros::NodeV.new(def_node, "Def").as(Macros::Value)
      hooks = (@def_map[ns].members["method_added"]? || [] of Site).select(&.item.kind.macro?)
      @method_added_running = true
      begin
        hooks.each do |hook_site|
          expand_hook("method_added", hook_site, def_node, ns, file, raw, depth, parent_span_map, args: [def_val], parent_exp_id: parent_exp_id)
        end
      ensure
        @method_added_running = false
      end
    end

    private def run_finished_hooks : Nil
      return if @finished_hooks.empty?
      @in_finished_hooks = true
      idx = 0
      ran = 0
      begin
        while idx < @finished_hooks.size
          if @max_finished_hooks > 0 && ran >= @max_finished_hooks
            @hooks_capped = true
            break
          end
          if finished_budget_exhausted?
            @hooks_capped = true
            break
          end
          hook_site, owner_ns = @finished_hooks[idx]
          idx += 1
          ran += 1
          # One hook's `{% skip_file %}` must not swallow the next hook's output.
          @skip_current_scope = false
          maybe_yield
          expand_hook("finished", hook_site, nil, owner_ns, hook_site.file, hook_site.item.range, 0, nil)
        end
      ensure
        @in_finished_hooks = false
      end
    end

    private def annotation_sibling?(node : Syntax::Node) : Bool
      anchor = node
      if (parent = node.parent) && parent.kind.visibility_modifier?
        anchor = parent
      end
      prev = anchor.prev_sibling
      while prev
        return true if prev.kind.annotation_node?
        break unless prev.kind.comment?
        prev = prev.prev_sibling
      end
      false
    end

    private def full_file_node(file : FileId, range : TextRange) : Syntax::Node?
      text = read_file_text(file) || return nil
      tree = @syntax_trees[file] ||= Syntax::Parser.parse(text)
      node_in_tree(tree, range)
    end

    # Returns true when the inline macro expanded (even if it emitted nothing).
    # False is fail-closed: a `{% if %}` / `{% begin %}` then keeps its static items.
    private def process_inline_macro(
      im : Items::InlineMacro,
      file : FileId,
      ns : TypeId,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      parent_tree : Syntax::Tree?,
      inline_vars : Hash(String, Macros::Value),
      metadata : CallMetadata?,
      parent_exp_id : UInt32? = nil,
    ) : Bool
      return false if Items::Cond.all(im.conditions, @flags) == false
      maybe_yield
      return false if expansion_budget_exhausted?(depth, inline_label(im.kind), file)

      with_root_budget(depth) do
        real_file, real_range = if psm = parent_span_map
                                  f, r, _ = psm.to_source(im.range)
                                  {f, r}
                                else
                                  {file, im.range}
                                end

        text : String? = nil
        composed_span_map : Macros::SpanMap? = nil
        reads : Array(HostRead)? = nil
        cache_key : ExpansionCache::Key? = nil
        skipped = false
        cached_reads : Array(HostRead)? = nil
        cached_tree : Items::ItemTree? = nil
        decl_host : DeclHost? = nil

        if depth == 0 && (cache = @cache)
          cache_key = ExpansionCache::Key.new(
            macro_file: real_file,
            macro_range: im.range,
            macro_fingerprint: 0x1000_0000_u64 + im.kind.value.to_u64,
            call_file: real_file,
            call_range: real_range,
            call_text_hash: im.text_hash,
            scope_full_name: @def_map[ns].full_name,
            owner_kind: cache_owner_kind(ns),
          )
          if hit = lookup_cached_expansion(cache, cache_key, persistable: true)
            if hit.failed
              record_method_reflection_reads(hit.reads)
              record_failure("inline_cached_failure", "cached failure", inline_label(im.kind), real_file, real_file, real_range, depth)
              return false
            end
            text = hit.text
            composed_span_map = hit.span_map
            skipped = hit.skipped_file
            cached_reads = hit.reads
            cached_tree = hit.raw_tree
          end
        end

        if text.nil? || composed_span_map.nil?
          node = if pt = parent_tree
                   node_in_tree(pt, im.range)
                 else
                   parse_node_at(file, im.range)
                 end
          return false unless node

          decl_host = DeclHost.new(
            @def_map,
            ns,
            real_file,
            flags: @flags,
            crystal_version: @crystal_version,
            node_loader: @node_loader,
            file_path: @file_path,
          )
          file_str = @file_path.call(real_file) || ""
          call_file_arg = parent_span_map ? VIRTUAL_FILE_ID : file

          res = Macros::Expander.new(decl_host, step_limit: STEP_LIMIT, max_output: MAX_OUTPUT, stdout_io: @stdout_io)
            .expand_inline_with_spans(node, file_str, call_file_arg, vars: inline_vars)
          got = res.text
          span_map = res.span_map
          unless res.ok? && got && span_map
            deduped = DeclHost.dedupe_reads(decl_host.reads)
            record_method_reflection_reads(deduped)
            record_failure("inline_eval", res.failure.try(&.message), inline_label(im.kind), real_file, real_file, real_range, depth)
            if depth == 0 && cache_key && (cache = @cache)
              cache.store(cache_key, ExpansionCache::Entry.new(nil, nil, 0_u64, deduped, failed: true))
            end
            return false
          end

          text = got
          composed_span_map = parent_span_map ? parent_span_map.compose(span_map, VIRTUAL_FILE_ID) : span_map
          reads = DeclHost.dedupe_reads(decl_host.reads)
          skipped = res.skipped_file?
        end

        record_method_reflection_reads(reads || cached_reads)
        body = text.not_nil!
        if body.strip.empty?
          mutated_constants = false
          if dh = decl_host
            begin
              mutated_constants = dh.commit_constants(@pinned_tree_ids)
            rescue ex : Macros::Failed
              record_failure("inline_const_commit", ex.message, inline_label(im.kind), real_file, real_file, real_range, depth)
              return false
            end
          end
          metadata.try &.forward(im.visibility, im.doc, im.annotations)
          if !mutated_constants && depth == 0 && cache_key && reads && (cache = @cache)
            store_cached_expansion(
              cache,
              cache_key,
              ExpansionCache::Entry.new(body, composed_span_map, 0_u64, reads, skipped_file: skipped),
              persistable: true,
            )
          end
          @skip_current_scope = true if skipped
          return true
        end

        lowered = lowered_expansion(body, ns, cached_tree)
        unless lowered
          record_failure("inline_invalid_syntax", "invalid expansion syntax", inline_label(im.kind), real_file, real_file, real_range, depth, body)
          if depth == 0 && cache_key && reads && (cache = @cache)
            cache.store(cache_key, ExpansionCache::Entry.new(nil, nil, 0_u64, reads, failed: true))
          end
          return false
        end
        child_tree, exp_tree_cst, wrap_lib = lowered
        mutated_constants = false
        if dh = decl_host
          begin
            mutated_constants = dh.commit_constants(@pinned_tree_ids)
          rescue ex : Macros::Failed
            if t = exp_tree_cst
              t.dispose unless @pinned_tree_ids.includes?(t.object_id)
            end
            record_failure("inline_const_commit", ex.message, inline_label(im.kind), real_file, real_file, real_range, depth)
            return false
          end
        end
        if !mutated_constants && depth == 0 && cache_key && reads && (cache = @cache)
          store_cached_expansion(
            cache,
            cache_key,
            ExpansionCache::Entry.new(
              body, composed_span_map, child_tree.fingerprint, reads,
              skipped_file: skipped, raw_tree: child_tree.deep_clone,
            ),
            persistable: true,
          )
        end
        macro_name = inline_label(im.kind)
        macro_site = Site.new(real_file, Items::Item.new(
          Items::ItemKind::Macro, macro_name, real_range, real_range, origin: Items::Origin::Macro))
        install_expansion(
          call_file: real_file,
          call_range: real_range,
          macro_name: macro_name,
          macro_site: macro_site,
          text: body,
          span_map: composed_span_map.not_nil!,
          child_tree: child_tree,
          exp_tree: exp_tree_cst,
          ns: ns,
          depth: depth,
          metadata: metadata_for_call(metadata, im.visibility, im.doc, im.annotations),
          reads: reads || cached_reads || [] of HostRead,
          skipped_file: skipped,
          eval_scope: ns,
          mutates_constants: mutated_constants,
          parent_id: parent_exp_id,
          wrap_lib: wrap_lib,
        )
        @skip_current_scope = true if skipped
        true
      end
    end

    private def expand_hook(
      hook_name : String,
      hook_site : Site,
      trigger_node : Syntax::Node?,
      ns : TypeId,
      trigger_file : FileId,
      trigger_range : TextRange,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      *,
      args : Array(Macros::Value) = [] of Macros::Value,
      parent_exp_id : UInt32? = nil,
    ) : Nil
      maybe_yield
      return if expansion_budget_exhausted?(depth, hook_name, trigger_file)

      with_root_budget(depth) do
        real_trigger_file, real_trigger_range = if psm = parent_span_map
                                                  f, r, _ = psm.to_source(trigger_range)
                                                  {f, r}
                                                else
                                                  {trigger_file, trigger_range}
                                                end

        text : String? = nil
        composed_span_map : Macros::SpanMap? = nil
        reads : Array(HostRead)? = nil
        cache_key : ExpansionCache::Key? = nil
        skipped = false
        cached_reads : Array(HostRead)? = nil
        cached_tree : Items::ItemTree? = nil
        decl_host : DeclHost? = nil

        persistable = hook_site.item.expansion.nil?
        if depth == 0 && args.empty? && (cache = @cache)
          if mfp = macro_body_fingerprint(hook_site)
            scope_name = @def_map[ns].full_name
            call_text_hash = StableHash.hash("hook\0#{hook_name}\0#{real_trigger_range.start}:#{real_trigger_range.end}\0#{scope_name}")
            cache_key = ExpansionCache::Key.new(
              macro_file: hook_site.file,
              macro_range: hook_site.item.range,
              macro_fingerprint: mfp,
              call_file: real_trigger_file,
              call_range: real_trigger_range,
              call_text_hash: call_text_hash,
              scope_full_name: scope_name,
              owner_kind: cache_owner_kind(ns),
            )
            if hit = lookup_cached_expansion(cache, cache_key, persistable: persistable)
              if hit.failed
                record_method_reflection_reads(hit.reads)
                record_failure("hook_cached_failure", "cached failure", hook_name, hook_site.file, real_trigger_file, real_trigger_range, depth)
                return
              end
              text = hit.text
              composed_span_map = hit.span_map
              skipped = hit.skipped_file
              cached_reads = hit.reads
              cached_tree = hit.raw_tree
            end
          end
        end

        if text.nil? || composed_span_map.nil?
          macro_def = load_macro_def(hook_site) || return
          decl_host = DeclHost.new(
            @def_map,
            ns,
            real_trigger_file,
            flags: @flags,
            crystal_version: @crystal_version,
            node_loader: @node_loader,
            file_path: @file_path,
          )
          file_str = @file_path.call(real_trigger_file) || ""
          trigger_file_arg = parent_span_map ? VIRTUAL_FILE_ID : trigger_file
          macro_file_arg = hook_site.item.expansion ? VIRTUAL_FILE_ID : hook_site.file

          res = Macros::Expander.new(decl_host, step_limit: STEP_LIMIT, max_output: MAX_OUTPUT, stdout_io: @stdout_io)
            .expand_hook_with_spans(macro_def, trigger_node, file_str, trigger_file_arg, trigger_range, macro_file_arg, args: args)
          got = res.text
          span_map = res.span_map
          unless res.ok? && got && span_map
            deduped = DeclHost.dedupe_reads(decl_host.reads)
            record_method_reflection_reads(deduped)
            record_failure("hook_eval", res.failure.try(&.message), hook_name, hook_site.file, real_trigger_file, real_trigger_range, depth)
            if depth == 0 && cache_key && (cache = @cache)
              cache.store(cache_key, ExpansionCache::Entry.new(nil, nil, 0_u64, deduped, failed: true))
            end
            return
          end

          text = got
          span_map = retag_synthesized_macro(span_map, hook_site)
          composed_span_map = parent_span_map ? parent_span_map.compose(span_map, VIRTUAL_FILE_ID) : span_map
          reads = DeclHost.dedupe_reads(decl_host.reads)
          skipped = res.skipped_file?
        end

        record_method_reflection_reads(reads || cached_reads)
        body = text.not_nil!
        if body.strip.empty?
          mutated_constants = false
          if dh = decl_host
            begin
              mutated_constants = dh.commit_constants(@pinned_tree_ids)
            rescue ex : Macros::Failed
              record_failure("hook_const_commit", ex.message, hook_name, hook_site.file, real_trigger_file, real_trigger_range, depth)
              return
            end
          end
          if !mutated_constants && depth == 0 && cache_key && reads && (cache = @cache)
            store_cached_expansion(
              cache,
              cache_key,
              ExpansionCache::Entry.new(body, composed_span_map, 0_u64, reads, skipped_file: skipped),
              persistable: persistable,
            )
          end
          @skip_current_scope = true if skipped
          return
        end

        lowered = lowered_expansion(body, ns, cached_tree)
        unless lowered
          record_failure("hook_invalid_syntax", "invalid expansion syntax", hook_name, hook_site.file, real_trigger_file, real_trigger_range, depth, body)
          if depth == 0 && cache_key && reads && (cache = @cache)
            cache.store(cache_key, ExpansionCache::Entry.new(nil, nil, 0_u64, reads, failed: true))
          end
          return
        end
        child_tree, exp_tree_cst, wrap_lib = lowered
        mutated_constants = false
        if dh = decl_host
          begin
            mutated_constants = dh.commit_constants(@pinned_tree_ids)
          rescue ex : Macros::Failed
            if t = exp_tree_cst
              t.dispose unless @pinned_tree_ids.includes?(t.object_id)
            end
            record_failure("hook_const_commit", ex.message, hook_name, hook_site.file, real_trigger_file, real_trigger_range, depth)
            return
          end
        end
        if !mutated_constants && depth == 0 && cache_key && reads && (cache = @cache)
          store_cached_expansion(
            cache,
            cache_key,
            ExpansionCache::Entry.new(
              body, composed_span_map, child_tree.fingerprint, reads,
              skipped_file: skipped, raw_tree: child_tree.deep_clone,
            ),
            persistable: persistable,
          )
        end

        install_expansion(
          call_file: real_trigger_file,
          call_range: real_trigger_range,
          macro_name: hook_name,
          macro_site: hook_site,
          text: body,
          span_map: composed_span_map.not_nil!,
          child_tree: child_tree,
          exp_tree: exp_tree_cst,
          ns: ns,
          depth: depth,
          reads: reads || cached_reads || [] of HostRead,
          skipped_file: skipped,
          eval_scope: ns,
          mutates_constants: mutated_constants,
          parent_id: parent_exp_id,
          wrap_lib: wrap_lib,
        )
        @skip_current_scope = true if skipped
      end
    end

    private def install_expansion(
      *,
      call_file : FileId,
      call_range : TextRange,
      macro_name : String,
      macro_site : Site,
      text : String,
      span_map : Macros::SpanMap,
      child_tree : Items::ItemTree,
      exp_tree : Syntax::Tree?,
      ns : TypeId,
      depth : Int32,
      reads : Array(HostRead) = [] of HostRead,
      skipped_file : Bool = false,
      eval_scope : TypeId? = nil,
      metadata : CallMetadata? = nil,
      mutates_constants : Bool = false,
      parent_id : UInt32? = nil,
      wrap_lib : Bool = false,
    ) : Nil
      exp_tree_owned = exp_tree
      begin
        exp = @def_map.expansions.add(
          call_file,
          call_range,
          macro_name,
          macro_site,
          text,
          span_map,
          [] of Items::Item,
          child_tree.fingerprint,
          reads: reads,
          skipped_file: skipped_file,
          eval_scope: eval_scope,
          owner_ns: ns,
          mutates_constants: mutates_constants,
          raw_structural_fingerprint: child_tree.structural_fingerprint,
          parent_id: parent_id,
          wrap_lib: wrap_lib,
        )
        record_stored_expansion(text.bytesize)
        raw_ranges = {} of UInt64 => TextRange
        item_files = {} of UInt64 => FileId
        child_tree.items.each do |it|
          map_item_spans(it, span_map, exp.id, raw_ranges, item_files)
        end
        exp.root_items.concat(child_tree.items)
        walk_scope(
          file: call_file,
          ns: ns,
          items: child_tree.items,
          requires: child_tree.requires,
          top_mixins: child_tree.mixins,
          mixins: nil,
          macro_calls: child_tree.macro_calls,
          inline_macros: child_tree.inline_macros,
          owner_site: nil,
          depth: depth + 1,
          parent_span_map: span_map,
          parent_tree: exp_tree,
          exp: exp,
          raw_ranges: raw_ranges,
          item_files: item_files,
          propagate_skip: true,
          metadata: metadata,
        )
        if (tree = exp_tree_owned) && defines_macro?(child_tree)
          exp_tree_owned = nil if @def_map.expansions.seed_tree(exp.id, tree)
        end
      ensure
        if tree = exp_tree_owned
          tree.dispose unless @pinned_tree_ids.includes?(tree.object_id)
        end
      end
    end

    # A macro generated by another macro is parsed from that expansion's
    # text. Tag its `MacroDef` segments with the generated macro's real
    # file and range, not the expansion-local offsets.
    private def retag_synthesized_macro(span_map : Macros::SpanMap, macro_site : Site) : Macros::SpanMap
      return span_map unless macro_site.item.expansion
      span_map.retag_macro_defs(VIRTUAL_FILE_ID, macro_site.file, macro_site.item.range)
    end

    private def map_item_spans(
      item : Items::Item,
      span_map : Macros::SpanMap,
      exp_id : UInt32,
      raw_ranges : Hash(UInt64, TextRange),
      item_files : Hash(UInt64, FileId),
    ) : Nil
      raw_range = item.range
      raw_name_range = item.name_range
      raw_ranges[item.object_id] = raw_range

      mapped_file, mapped_range, rkind = span_map.to_source(raw_range)
      _, mapped_name_range, _ = span_map.to_source(raw_name_range)
      item_files[item.object_id] = mapped_file

      mapped_param_ranges = if sig = item.signature
                              sig.params.map { |p| span_map.to_source(p.range)[1] }
                            end

      was_builtin = item.origin.macro? || item.builtin_macro?
      mapped_origin = item.origin.assigned_or_param? ? item.origin : Items::Origin::Macro
      item.apply_mapped_spans(
        mapped_range,
        mapped_name_range,
        origin: mapped_origin,
        expansion: rkind.exact? ? nil : {exp_id, raw_range},
        exact_source: rkind.exact?,
        builtin_macro: was_builtin,
        param_ranges: mapped_param_ranges,
      )

      item.children.each { |c| map_item_spans(c, span_map, exp_id, raw_ranges, item_files) }
    end

    # -- CST loading helpers -------------------------------------------------

    private def load_macro_def(site : Site) : Syntax::Node?
      node = if exp_ref = site.item.expansion
               @def_map.expansions.node_at(exp_ref[0], exp_ref[1])
             else
               parse_node_at(site.file, site.item.range)
             end
      node && node.kind.macro_def? ? node : nil
    end

    private def load_site_node(def_map : DefMap, site : Site) : Syntax::Node?
      if exp_ref = site.item.expansion
        return def_map.expansions.node_at(exp_ref[0], exp_ref[1])
      end
      return nil if site.item.origin.compiler?
      # Range-only parses drop preceding annotations. Load from the full file
      # tree when the item carries annotations so `Def#annotation` sees them.
      if (site.item.kind.def? || site.item.kind.macro?) && !site.item.annotations.empty?
        if full = full_file_node(site.file, site.item.range)
          return full
        end
      end
      parse_node_at(site.file, site.item.range)
    end

    private def macro_body_fingerprint(site : Site) : UInt64?
      if exp_ref = site.item.expansion
        exp = @def_map.expansions[exp_ref[0]]? || return nil
        r = exp_ref[1]
        return nil if r.end > exp.text.bytesize
        return StableHash.hash(exp.text.byte_slice(r.start, r.size))
      end
      text = read_file_text(site.file) || return nil
      r = site.item.range
      return nil if r.end > text.bytesize
      StableHash.hash(text.byte_slice(r.start, r.size))
    end

    private def read_file_text(file : FileId) : String?
      return @text_cache[file] if @text_cache.has_key?(file)
      @text_cache[file] = @file_text.call(file)
    end

    private def line_index_for(file : FileId, text : String) : LineIndex
      @line_index_cache[file] ||= LineIndex.new(text)
    end

    private def parse_node_at(file : FileId, range : TextRange) : Syntax::Node?
      key = {file, range}
      return @node_cache[key] if @node_cache.has_key?(key)
      text = read_file_text(file)
      unless text
        @node_cache[key] = nil
        return nil
      end
      @node_cache[key] = parse_node_from_text(text, line_index_for(file, text), range)
    end

    private def parse_node_from_text(text : String, line_index : LineIndex, range : TextRange) : Syntax::Node?
      return nil if range.empty? || range.start > range.end || range.end > text.bytesize
      tree = Syntax::Parser.parse_ranges(text, [range], line_index)
      node = node_in_tree(tree, range)
      if node
        @range_trees << tree
      else
        tree.dispose
      end
      node
    end

    private def parse_call_at(file : FileId, range : TextRange) : Syntax::Node?
      key = {file, range}
      return @node_cache[key] if @node_cache.has_key?(key)
      text = read_file_text(file)
      unless text
        @node_cache[key] = nil
        return nil
      end
      @node_cache[key] = parse_call_from_text(text, line_index_for(file, text), range)
    end

    private def parse_call_from_text(text : String, line_index : LineIndex, range : TextRange) : Syntax::Node?
      return nil if range.empty? || range.start > range.end || range.end > text.bytesize
      tree = Syntax::Parser.parse_ranges(text, [range], line_index)
      node = call_node_in_tree(tree, range)
      if node
        @range_trees << tree
      else
        tree.dispose
      end
      node
    end

    private def tree_offset(tree : Syntax::Tree) : UInt32
      tree.text.starts_with?(LIB_WRAP_PREFIX) ? LIB_WRAP_OFFSET : 0_u32
    end

    private def call_node_in_tree(tree : Syntax::Tree, range : TextRange) : Syntax::Node?
      if exact = node_in_tree(tree, range)
        return exact
      end
      off = tree_offset(tree)
      shifted = off > 0 ? TextRange.new(range.start + off, range.end + off) : range
      return nil if shifted.start >= shifted.end || shifted.end > tree.text.bytesize
      node = tree.node_at(shifted.start, shifted.start, named: true)
      best : Syntax::Node? = nil
      while n = node
        break if n == tree.root
        if n.start_byte == shifted.start && shifted.covers?(n.range) && (n.kind.call? || n.kind.index_call?)
          best = n
        end
        node = n.parent
      end
      best
    end

    private def node_in_tree(tree : Syntax::Tree, range : TextRange) : Syntax::Node?
      off = tree_offset(tree)
      shifted = off > 0 ? TextRange.new(range.start + off, range.end + off) : range
      return nil if shifted.start > shifted.end || shifted.end > tree.text.bytesize
      if off == 0
        if direct = tree.root.named_children.find { |c| c.range == shifted }
          return direct
        end
      end
      node = tree.node_at(shifted.start, shifted.end, named: true)
      while n = node
        return n if n.range == shifted && n != tree.root
        node = n.parent
      end
      nil
    end

    # -- early-cutoff helpers ------------------------------------------------

    private def collect_matching_calls(
      def_map : DefMap,
      old_items : Array(Items::Item),
      new_items : Array(Items::Item),
      old_scope_calls : Array(Items::MacroCall),
      new_scope_calls : Array(Items::MacroCall),
      old_inlines : Array(Items::InlineMacro),
      new_inlines : Array(Items::InlineMacro),
      ns : TypeId,
      old_dest : Array({Items::MacroCall, TypeId}),
      new_dest : Array(Items::MacroCall),
      old_inline_dest : Array(Items::InlineMacro),
      new_inline_dest : Array(Items::InlineMacro),
      old_to_new : Hash(UInt64, Items::Item),
    ) : Bool
      return false unless old_items.size == new_items.size && old_scope_calls.size == new_scope_calls.size
      return false unless inline_macros_match?(old_inlines, new_inlines)

      old_scope_calls.each { |c| old_dest << {c, ns} }
      new_dest.concat(new_scope_calls)
      old_inline_dest.concat(old_inlines)
      new_inline_dest.concat(new_inlines)

      old_items.each_with_index do |old_it, i|
        new_it = new_items[i]
        return false unless old_it.kind == new_it.kind && old_it.name == new_it.name
        old_to_new[old_it.object_id] = new_it

        if old_it.kind.namespace?
          next if Items::Cond.all(old_it.conditions, @flags) == false
          child_ns = resolve_item_namespace(def_map, old_it, ns) || return false
          return false unless collect_matching_calls(
                                def_map,
                                old_it.children,
                                new_it.children,
                                old_it.macro_calls,
                                new_it.macro_calls,
                                old_it.inline_macros,
                                new_it.inline_macros,
                                child_ns,
                                old_dest,
                                new_dest,
                                old_inline_dest,
                                new_inline_dest,
                                old_to_new,
                              )
        end
      end
      true
    end

    private def inline_macros_match?(old_ims : Array(Items::InlineMacro), new_ims : Array(Items::InlineMacro)) : Bool
      return false unless old_ims.size == new_ims.size
      old_ims.each_with_index do |old_im, i|
        new_im = new_ims[i]
        return false unless old_im.kind == new_im.kind && old_im.order == new_im.order && old_im.text_hash == new_im.text_hash
      end
      true
    end

    private def collect_updated_mapped_namespaces(
      def_map : DefMap,
      old_items : Array(Items::Item),
      new_items : Array(Items::Item),
      ns : TypeId,
      span_map : Macros::SpanMap,
      raw_ranges : Hash(UInt64, TextRange),
      dest : Array({FileId, TextRange, TypeId}),
    ) : Bool
      return false unless old_items.size == new_items.size
      old_items.each_with_index do |old_it, i|
        new_it = new_items[i]
        return false unless old_it.kind == new_it.kind && old_it.name == new_it.name
        next unless old_it.kind.namespace?
        next if Items::Cond.all(old_it.conditions, @flags) == false
        target = resolve_item_namespace(def_map, old_it, ns) || return false
        if raw_range = raw_ranges[new_it.object_id]?
          child_ns_ranges = new_it.children.compact_map do |c|
            raw_ranges[c.object_id]? if c.kind.namespace?
          end
          span_map.yield_exact_segments(within: raw_range).each do |seg|
            seg_out = TextRange.new(seg.out_start, seg.out_end)
            next if child_ns_ranges.any? { |cr| cr.covers?(seg_out) }
            dest << {seg.file, TextRange.new(seg.src_start, seg.src_end), target}
          end
        end
        return false unless collect_updated_mapped_namespaces(
                              def_map,
                              old_it.children,
                              new_it.children,
                              target,
                              span_map,
                              raw_ranges,
                              dest,
                            )
      end
      true
    end

    private def resolve_item_namespace(def_map : DefMap, item : Items::Item, parent_ns : TypeId) : TypeId?
      h = item.header
      path = h ? h.path : [item.name]
      cur = (h && h.global) ? DefMap::PROGRAM : parent_ns
      path.each_with_index do |seg, i|
        last = i == path.size - 1
        if i == 0 && !last
          cur = def_map.lookup_path_item(seg, cur, lookup_self: true, lookup_in_namespace: true) || return nil
        else
          cur = def_map[cur].types[seg]? || return nil
        end
      end
      cur
    end

    private def sync_expansion_refs(old_item : Items::Item, new_item : Items::Item) : Nil
      old_item.expansion = new_item.expansion
      old_item.exact_source = new_item.exact_source?
      old_item.builtin_macro = new_item.builtin_macro?
      old_item.children.each_with_index do |c, i|
        new_item.children[i]?.try { |nc| sync_expansion_refs(c, nc) }
      end
    end

    private def all_descendants_of_root?(matching : Array(Expansion), root_id : UInt32) : Bool
      by_id = {} of UInt32 => Expansion
      matching.each { |e| by_id[e.id] = e }
      matching.all? do |e|
        cur = e.id
        steps = 0
        ok = false
        while steps <= matching.size
          if cur == root_id
            ok = true
            break
          end
          pid = by_id[cur]?.try(&.parent_id) || break
          cur = pid
          steps += 1
        end
        ok
      end
    end

    private def collect_subtree(matching : Array(Expansion), root_id : UInt32) : Array(Expansion)
      result = [] of Expansion
      queue = [root_id]
      idx = 0
      while idx < queue.size
        cur = queue[idx]
        idx += 1
        matching.each do |e|
          if e.id == cur
            result << e
          elsif e.parent_id == cur
            queue << e.id
          end
        end
      end
      result
    end

    private def has_inline_macros?(tree : Items::ItemTree) : Bool
      return true unless tree.inline_macros.empty?
      tree.each_item do |item|
        return true unless item.inline_macros.empty?
      end
      false
    end

    private def collect_tree_macro_calls(
      def_map : DefMap,
      tree : Items::ItemTree,
      ns : TypeId,
      dest : Array({Items::MacroCall, TypeId}),
    ) : Bool
      tree.macro_calls.each { |c| dest << {c, ns} }
      collect_item_macro_calls(def_map, tree.items, ns, dest)
    end

    private def collect_item_macro_calls(
      def_map : DefMap,
      items : Array(Items::Item),
      ns : TypeId,
      dest : Array({Items::MacroCall, TypeId}),
    ) : Bool
      items.each do |item|
        next unless item.kind.namespace?
        next if Items::Cond.all(item.conditions, @flags) == false
        child_ns = resolve_item_namespace(def_map, item, ns) || return false
        item.macro_calls.each { |c| dest << {c, child_ns} }
        return false unless collect_item_macro_calls(def_map, item.children, child_ns, dest)
      end
      true
    end

    private def item_has_range?(items : Array(Items::Item), target : TextRange) : Bool
      items.each do |item|
        return true if item.range == target
        return true if item_has_range?(item.children, target)
      end
      false
    end

    private def item_declaration_digest(item : Items::Item) : UInt64
      StableHash.hash(String.build { |io| item.declaration_fingerprint(io) })
    end

    private def item_shallow_declaration_digest(item : Items::Item) : UInt64
      StableHash.hash(String.build { |io| item.declaration_fingerprint(io, include_children: false) })
    end

    private def plain_editable_def?(item : Items::Item) : Bool
      return false unless item.kind.def? && item.origin.source? && item.expansion.nil? && item.conditions.empty?
      recv = item.signature.try(&.receiver)
      recv.nil? || recv == "self"
    end

    private def collect_item_move_pairs(
      old_items : Array(Items::Item),
      new_items : Array(Items::Item),
      move_pairs : Array({Items::Item, Items::Item}),
      statement_pairs : Array({TextRange, TextRange}),
    ) : Nil
      old_items.each_with_index do |old_it, i|
        new_it = new_items[i]? || break
        statement_pairs << {old_it.range, new_it.range}
        move_pairs << {old_it, new_it}
        collect_item_move_pairs(old_it.children, new_it.children, move_pairs, statement_pairs)
      end
    end

    private def significant_old_call?(
      def_map : DefMap,
      file : FileId,
      file_exps : Array(Expansion),
      call : Items::MacroCall,
      ns : TypeId,
    ) : Bool
      return false if Items::Cond.all(call.conditions, @flags) == false
      return true if call.builtin
      return true if file_exps.any? { |e| call.range.covers?(e.call_range) }
      !lookup_macro_in(def_map, call, ns, file).nil?
    end

    private def significant_call_same?(a : Items::MacroCall, b : Items::MacroCall) : Bool
      a.receiver == b.receiver &&
        a.name == b.name &&
        a.has_block == b.has_block &&
        a.pos_count == b.pos_count &&
        a.named_keys == b.named_keys &&
        a.has_splat == b.has_splat &&
        a.has_double_splat == b.has_double_splat &&
        a.visibility == b.visibility &&
        a.doc == b.doc &&
        a.annotations == b.annotations &&
        a.conditions == b.conditions &&
        a.builtin == b.builtin &&
        a.text_hash == b.text_hash
    end

    private def non_macro_new_call?(def_map : DefMap, file : FileId, call : Items::MacroCall, ns : TypeId) : Bool
      return true if Items::Cond.all(call.conditions, @flags) == false
      !call.builtin && lookup_macro_in(def_map, call, ns, file).nil?
    end

    private def collect_non_macro_or_def_scope(
      *,
      def_map : DefMap,
      file : FileId,
      file_exps : Array(Expansion),
      old_items : Array(Items::Item),
      new_items : Array(Items::Item),
      old_reqs : Array(Items::Require)?,
      new_reqs : Array(Items::Require)?,
      old_top_mixins : Array(Items::TopLevelMixin)?,
      new_top_mixins : Array(Items::TopLevelMixin)?,
      old_mixins : Array(Items::Mixin)?,
      new_mixins : Array(Items::Mixin)?,
      old_calls : Array(Items::MacroCall),
      new_calls : Array(Items::MacroCall),
      old_inlines : Array(Items::InlineMacro),
      new_inlines : Array(Items::InlineMacro),
      ns : TypeId,
      statement_pairs : Array({TextRange, TextRange}),
      move_pairs : Array({Items::Item, Items::Item}),
      children_splices : Array({Items::Item, Array(Items::Item)}),
      added_defs : Array({TypeId, Items::Item}),
      removed_defs : Array({TypeId, Items::Item}),
    ) : Array(Items::Item)?
      return nil unless (old_reqs ? old_reqs.size : 0) == (new_reqs ? new_reqs.size : 0)
      return nil unless (old_top_mixins ? old_top_mixins.size : 0) == (new_top_mixins ? new_top_mixins.size : 0)
      return nil unless (old_mixins ? old_mixins.size : 0) == (new_mixins ? new_mixins.size : 0)
      return nil unless old_inlines.size == new_inlines.size

      if old_reqs && new_reqs
        old_reqs.each_with_index do |orq, i|
          nrq = new_reqs[i]
          return nil unless orq.path == nrq.path && orq.conditions == nrq.conditions
        end
      end

      if old_top_mixins && new_top_mixins
        old_top_mixins.each_with_index do |om, i|
          nm = new_top_mixins[i]
          return nil unless om.path == nm.path && om.extend == nm.extend && om.conditions == nm.conditions
          statement_pairs << {om.range, nm.range}
        end
      end

      if old_mixins && new_mixins
        old_mixins.each_with_index do |om, i|
          nm = new_mixins[i]
          return nil unless om.path == nm.path && om.extend == nm.extend && om.conditions == nm.conditions
          statement_pairs << {om.range, nm.range}
        end
      end

      old_inlines.each_with_index do |oim, i|
        nim = new_inlines[i]
        return nil unless oim.kind == nim.kind &&
                          oim.visibility == nim.visibility &&
                          oim.doc == nim.doc &&
                          oim.annotations == nim.annotations &&
                          oim.conditions == nim.conditions &&
                          oim.text_hash == nim.text_hash
        statement_pairs << {oim.range, nim.range}
      end

      old_sig_orders = [] of {UInt32, Int32}
      new_sig_orders = [] of {UInt32, Int32}
      ni = 0
      sig_k = 0
      old_calls.each do |oc|
        next unless significant_old_call?(def_map, file, file_exps, oc, ns)
        matched = false
        while ni < new_calls.size
          nc = new_calls[ni]
          ni += 1
          if significant_call_same?(oc, nc)
            old_sig_orders << {oc.order, sig_k}
            new_sig_orders << {nc.order, sig_k}
            statement_pairs << {oc.range, nc.range}
            sig_k += 1
            matched = true
            break
          else
            return nil unless non_macro_new_call?(def_map, file, nc, ns)
          end
        end
        return nil unless matched
      end
      while ni < new_calls.size
        return nil unless non_macro_new_call?(def_map, file, new_calls[ni], ns)
        ni += 1
      end

      old_anchored = [] of Items::Item
      old_buckets = {} of UInt64 => Deque({Int32, Items::Item})
      old_items.each_with_index do |it, idx|
        if plain_editable_def?(it)
          d = item_declaration_digest(it)
          (old_buckets[d] ||= Deque({Int32, Items::Item}).new) << {idx, it}
        else
          old_anchored << it
        end
      end
      new_anchored = [] of Items::Item
      new_items.each do |it|
        new_anchored << it unless plain_editable_def?(it)
      end
      return nil unless old_anchored.size == new_anchored.size

      # Verify relative order of non-plain-def declarations, directives, and significant calls.
      old_seq = [] of {UInt32, UInt8, Int32}
      new_seq = [] of {UInt32, UInt8, Int32}
      old_anchored.each_with_index { |it, i| old_seq << {it.order, 1_u8, i} }
      new_anchored.each_with_index { |it, i| new_seq << {it.order, 1_u8, i} }
      old_reqs.try &.each_with_index { |r, i| old_seq << {r.order, 2_u8, i} }
      new_reqs.try &.each_with_index { |r, i| new_seq << {r.order, 2_u8, i} }
      old_top_mixins.try &.each_with_index { |m, i| old_seq << {m.order, 3_u8, i} }
      new_top_mixins.try &.each_with_index { |m, i| new_seq << {m.order, 3_u8, i} }
      old_mixins.try &.each_with_index { |m, i| old_seq << {m.order, 4_u8, i} }
      new_mixins.try &.each_with_index { |m, i| new_seq << {m.order, 4_u8, i} }
      old_inlines.each_with_index { |im, i| old_seq << {im.order, 5_u8, i} }
      new_inlines.each_with_index { |im, i| new_seq << {im.order, 5_u8, i} }
      old_sig_orders.each { |ord, k| old_seq << {ord, 6_u8, k} }
      new_sig_orders.each { |ord, k| new_seq << {ord, 6_u8, k} }
      old_seq.sort_by!(&.[0])
      new_seq.sort_by!(&.[0])
      return nil unless old_seq.size == new_seq.size
      old_seq.each_with_index do |entry, i|
        other = new_seq[i]
        return nil unless entry[1] == other[1] && entry[2] == other[2]
      end

      old_anchored.each_with_index do |old_it, i|
        new_it = new_anchored[i]
        if old_it.kind.namespace?
          if Items::Cond.all(old_it.conditions, @flags) == false
            return nil unless item_declaration_digest(old_it) == item_declaration_digest(new_it)
            statement_pairs << {old_it.range, new_it.range}
            move_pairs << {old_it, new_it}
            collect_item_move_pairs(old_it.children, new_it.children, move_pairs, statement_pairs)
            next
          end
          return nil unless item_shallow_declaration_digest(old_it) == item_shallow_declaration_digest(new_it)
          statement_pairs << {old_it.range, new_it.range}
          move_pairs << {old_it, new_it}
          child_ns = resolve_item_namespace(def_map, old_it, ns) || return nil
          merged_children = collect_non_macro_or_def_scope(
            def_map: def_map,
            file: file,
            file_exps: file_exps,
            old_items: old_it.children,
            new_items: new_it.children,
            old_reqs: nil,
            new_reqs: nil,
            old_top_mixins: nil,
            new_top_mixins: nil,
            old_mixins: old_it.mixins,
            new_mixins: new_it.mixins,
            old_calls: old_it.macro_calls,
            new_calls: new_it.macro_calls,
            old_inlines: old_it.inline_macros,
            new_inlines: new_it.inline_macros,
            ns: child_ns,
            statement_pairs: statement_pairs,
            move_pairs: move_pairs,
            children_splices: children_splices,
            added_defs: added_defs,
            removed_defs: removed_defs,
          ) || return nil
          children_splices << {old_it, merged_children}
        else
          return nil unless item_declaration_digest(old_it) == item_declaration_digest(new_it)
          statement_pairs << {old_it.range, new_it.range}
          move_pairs << {old_it, new_it}
        end
      end

      merged_items = Array(Items::Item).new(new_items.size)
      anc_idx = 0
      last_matched_old_idx = -1
      new_items.each do |new_it|
        if plain_editable_def?(new_it)
          d = item_declaration_digest(new_it)
          if hit = old_buckets[d]?.try(&.shift?)
            old_idx, old_d = hit
            return nil if old_idx < last_matched_old_idx
            last_matched_old_idx = old_idx
            statement_pairs << {old_d.range, new_it.range}
            move_pairs << {old_d, new_it}
            merged_items << old_d
          else
            added_defs << {ns, new_it}
            merged_items << new_it
          end
        else
          merged_items << old_anchored[anc_idx]
          anc_idx += 1
        end
      end

      old_buckets.each_value do |deque|
        deque.each { |(_, old_d)| removed_defs << {ns, old_d} }
      end

      merged_items
    end

    private def can_apply_def_edits_in_place?(
      def_map : DefMap,
      file : FileId,
      new_tree : Items::ItemTree,
      statement_pairs : Array({TextRange, TextRange}),
      added_defs : Array({TypeId, Items::Item}),
      removed_defs : Array({TypeId, Items::Item}),
    ) : Bool
      affected_ns = Set(TypeId).new
      changed_names = Set(String).new
      class_def_names = Set(String).new
      removed_class_def_names = Set(String).new

      removed_defs.each do |(ns, old_d)|
        return false if def_map.attached_facts.has_key?(old_d.object_id)
        affected_ns << ns
        changed_names << old_d.name
        if old_d.signature.try(&.receiver) == "self"
          class_def_names << old_d.name
          removed_class_def_names << old_d.name
        end
      end

      added_defs.each do |(ns, new_d)|
        affected_ns << ns
        changed_names << new_d.name
        class_def_names << new_d.name if new_d.signature.try(&.receiver) == "self"
      end

      # Guard 1: `method_added` hooks on any affected namespace or its ancestors.
      affected_ns.each do |ns|
        return false if def_map.ancestors(ns).any? do |a|
                          def_map[a].members["method_added"]?.try(&.any?(&.item.kind.macro?)) || false
                        end
      end

      # Guard 2: static fallback suppression / shadowed built-in ranges.
      suppressed = def_map.expansions.suppressed_inline_ranges(file)
      shadowed = def_map.expansions.shadowed_builtin_ranges(file)
      if !suppressed.empty? || !shadowed.empty?
        return false if removed_defs.any? { |(_, it)| covered_by_any?(suppressed, it.range) || covered_by_any?(shadowed, it.range) }
        moved = statement_pairs.to_h
        new_suppressed = suppressed.map { |r| moved[r]? || r }
        new_shadowed = shadowed.map { |r| moved[r]? || r }
        return false if added_defs.any? { |(_, it)| covered_by_any?(new_suppressed, it.range) || covered_by_any?(new_shadowed, it.range) }
      end

      # Guard 3: declaration-time macro reflection over methods of affected namespaces.
      def_map.method_reflection_reads.each do |r|
        tid = DeclHost.type_id_by_full_name(def_map, r.type_name) || return false
        if r.query == "methods"
          return false if affected_ns.includes?(tid)
        elsif def_map.ancestors(tid).any? { |a| affected_ns.includes?(a) }
          return false
        end
      end

      # Guard 4: `def self.x` stops macro lookup of `x`.
      unless class_def_names.empty?
        return false if def_map.expansions.expansions.any? { |e| class_def_names.includes?(e.macro_name) }
        return false if tree_has_macro_call?(new_tree, class_def_names)
        unless removed_class_def_names.empty?
          return false if removed_class_def_names.any? do |name|
                            BUILTIN_NAMES.includes?(name) ||
                            def_map.types.any? { |t| t.members[name]?.try(&.any?(&.item.kind.macro?)) || false }
                          end
        end
      end

      # Guard 5: compiler facts for the same owner/name in this file.
      affected_ns.each do |ns|
        info = def_map[ns]
        changed_names.each do |name|
          {"", "self."}.each do |prefix|
            if sites = info.members["#{prefix}#{name}"]?
              return false if sites.any? { |s| s.file == file && s.item.origin.compiler? }
            end
          end
        end
      end

      true
    end

    private def record_method_reflection_reads(reads : Array(HostRead)?) : Nil
      return unless reads
      reads.each do |r|
        if r.is_a?(TypeMetaRead) && r.query.in?("methods", "all_methods", "has_method?")
          @def_map.method_reflection_reads << r
        end
      end
    end

    private def covered_by_any?(ranges : Array(TextRange), target : TextRange) : Bool
      ranges.any? { |r| r.covers?(target) }
    end

    private def tree_has_macro_call?(tree : Items::ItemTree, names : Set(String)) : Bool
      return true if tree.macro_calls.any? { |mc| names.includes?(mc.name) }
      found = false
      tree.each_item do |it|
        if it.macro_calls.any? { |mc| names.includes?(mc.name) }
          found = true
          break
        end
      end
      found
    end
  end
end
