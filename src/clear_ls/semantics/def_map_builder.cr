require "./def_map"
require "./decl_host"
require "../base/stable_hash"
require "../base/line_index"
require "../syntax"

module ClearLS::Semantics
  # Session-level bounded LRU cache of declaration-level macro expansions,
  # persisting across `DefMap` rebuilds on `Workspace::Index`.
  #
  # Entries are validated on lookup via `DeclHost.validate_reads?` so any
  # change to a reflected type, constant, method, flag, or compiler version
  # invalidates the cached result automatically.
  class ExpansionCache
    MAX_ENTRIES = 4096

    record Key,
      macro_file : FileId,
      macro_fingerprint : UInt64,
      call_file : FileId,
      call_range : TextRange,
      call_text_hash : UInt64,
      scope_id : TypeId,
      scope_full_name : String

    record Entry,
      text : String?,
      span_map : Macros::SpanMap?,
      raw_fingerprint : UInt64,
      reads : Array(HostRead),
      failed : Bool = false

    getter hits = 0
    getter misses = 0

    @entries = {} of Key => Entry
    @max_entries : Int32

    def initialize(@max_entries : Int32 = MAX_ENTRIES)
    end

    def size : Int32
      @entries.size
    end

    def clear : Nil
      @entries.clear
      @hits = 0
      @misses = 0
    end

    def lookup(
      key : Key,
      def_map : DefMap,
      flags : Set(String),
      crystal_version : String?,
      node_loader : Site -> Syntax::Node?,
    ) : Entry?
      if entry = @entries.delete(key)
        if DeclHost.validate_reads?(entry.reads, def_map, flags, crystal_version, node_loader)
          @entries[key] = entry
          @hits += 1
          return entry
        end
      end
      @misses += 1
      nil
    end

    def store(key : Key, entry : Entry) : Nil
      return if @max_entries <= 0
      @entries.delete(key)
      @entries.shift if @entries.size >= @max_entries
      @entries[key] = entry
    end
  end

  # Builds a `DefMap` by walking a program view in Crystal program order:
  # prelude, then view roots, visiting each `require` at its exact statement
  # position once per file, and expanding declaration-level macro calls in
  # place against the partial `DefMap`.
  class DefMapBuilder
    MAX_DEPTH      =      32
    MAX_EXPANSIONS =   2_000
    STEP_LIMIT     = 100_000
    MAX_OUTPUT     = 256 * 1024

    private VIRTUAL_FILE_ID = FileId.new(UInt32::MAX)

    getter visited = Set(FileId).new
    getter expansion_count = 0

    @def_map : DefMap
    @parser = Syntax::Parser.new
    @text_cache = {} of FileId => String?
    private LEVEL2_NAMES = Set{
      "getter", "getter?", "getter!", "setter", "property", "property?", "property!",
      "class_getter", "class_getter?", "class_getter!", "class_setter",
      "class_property", "class_property?", "class_property!",
      "record", "forward_missing_to",
    }

    @line_index_cache = {} of FileId => LineIndex
    @node_cache = {} of {FileId, TextRange} => Syntax::Node?
    @known_macro_names = Set(String).new
    @shadowed_level2 = Set(String).new
    @node_loader : Site -> Syntax::Node?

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
    )
      @def_map = DefMap.new(@flags)
      @node_loader = ->(site : Site) { load_site_node(@def_map, site) }
    end

    # Walks *roots* (typically `[prelude] + view_roots`) in program order,
    # followed by any unvisited files in *extra* (for `library_view`).
    def build(roots : Array(FileId), extra : Array(FileId) = [] of FileId) : DefMap
      @def_map = DefMap.new(@flags)
      @visited.clear
      @expansion_count = 0
      @known_macro_names.clear
      @shadowed_level2.clear
      @node_loader = ->(site : Site) { load_site_node(@def_map, site) }

      roots.each { |f| walk_file(f) }
      extra.each { |f| walk_file(f) }
      @def_map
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
    ) : Bool
      return false unless old_tree.structural_fingerprint == new_tree.structural_fingerprint
      return false if old_tree.fingerprint == new_tree.fingerprint

      old_calls = [] of {Items::MacroCall, TypeId}
      new_calls = [] of Items::MacroCall
      old_to_new_item = {} of UInt64 => Items::Item

      return false unless collect_matching_calls(
                            def_map,
                            old_tree.items,
                            new_tree.items,
                            old_tree.macro_calls,
                            new_tree.macro_calls,
                            DefMap::PROGRAM,
                            old_calls,
                            new_calls,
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

      prepared_updates = [] of {Expansion, TextRange, String, Macros::SpanMap, Array(Items::Item), Array({FileId, TextRange, TypeId})}
      prepared_shifts = [] of {Expansion, Int64}
      shifted_ids = Set(UInt32).new
      changed_count = 0

      old_calls.each_with_index do |(old_call, scope_ns), idx|
        new_call = new_calls[idx]
        return false unless old_call.name == new_call.name &&
                            old_call.receiver == new_call.receiver &&
                            old_call.order == new_call.order &&
                            old_call.level2 == new_call.level2

        if old_call.text_hash != new_call.text_hash
          next if Items::Cond.all(old_call.conditions, @flags) == false
          changed_count += 1

          matching = file_exps.select { |e| old_call.range.covers?(e.call_range) }
          return false unless matching.size == 1
          exp = matching[0]
          return false unless exp.call_range == old_call.range
          return false if exp.macro_site.item.expansion

          macro_def = if exp.macro_site.file == file
                        mrange = old_to_new_item[exp.macro_site.item.object_id]?.try(&.range) || exp.macro_site.item.range
                        parse_node_from_text(new_text, new_line_index, mrange)
                      else
                        parse_node_at(exp.macro_site.file, exp.macro_site.item.range)
                      end
          return false unless macro_def && macro_def.kind.macro_def?

          call_node = parse_node_from_text(new_text, new_line_index, new_call.range)
          return false unless call_node

          host = DeclHost.new(
            def_map,
            scope_ns,
            file,
            flags: @flags,
            crystal_version: @crystal_version,
            node_loader: loader,
          )
          res = Macros::Expander.new(host, step_limit: STEP_LIMIT, max_output: MAX_OUTPUT)
            .expand_with_spans(macro_def, call_node, file_str, file, exp.macro_site.file)
          return false unless res.ok?

          new_exp_text = res.text.not_nil!
          new_span_map = res.span_map.not_nil!
          new_cst = @parser.parse(new_exp_text)
          return false if new_cst.has_error?

          new_child_tree = Items::Lower.lower(new_cst)
          return false unless new_child_tree.fingerprint == exp.raw_fingerprint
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

          prepared_updates << {exp, new_call.range, new_exp_text, new_span_map, new_child_tree.items, new_mapped_ns}
        elsif old_call.range != new_call.range
          delta = new_call.range.start.to_i64 - old_call.range.start.to_i64
          file_exps.each do |exp|
            if old_call.range.covers?(exp.call_range) && shifted_ids.add?(exp.id)
              prepared_shifts << {exp, delta}
            end
          end
        end
      end

      return false if changed_count == 0

      prepared_updates.each do |(exp, new_call_range, new_exp_text, new_span_map, new_items, new_mapped_ns)|
        exp.root_items.each_with_index do |old_item, i|
          old_item.move_to(new_items[i])
          sync_expansion_refs(old_item, new_items[i])
        end
        exp.call_range = new_call_range
        exp.text = new_exp_text
        exp.span_map = new_span_map
        exp.mapped_namespaces.replace(new_mapped_ns)
        def_map.expansions.drop_tree(exp.id)
      end

      prepared_shifts.each do |(exp, delta)|
        DefMapBuilder.shift_expansion(exp, file, delta)
      end

      old_tree.move_to(new_tree) if move_tree
      def_map.positions_changed
      true
    end

    # Shifts recorded expansions in *def_map* for *file* when a non-macro edit
    # preserved the file's full `ItemTree#fingerprint` but moved `MacroCall`
    # byte offsets.
    def self.shift_expansions(
      def_map : DefMap,
      file : FileId,
      old_tree : Items::ItemTree,
      new_tree : Items::ItemTree,
    ) : Nil
      file_exps = def_map.expansions.for_file(file)
      return if file_exps.empty?

      old_calls = [] of Items::MacroCall
      new_calls = [] of Items::MacroCall
      collect_flat_calls(old_tree.items, old_tree.macro_calls, old_calls)
      collect_flat_calls(new_tree.items, new_tree.macro_calls, new_calls)
      return unless old_calls.size == new_calls.size

      shifted = Set(UInt32).new
      old_calls.each_with_index do |old_call, i|
        new_call = new_calls[i]
        next if old_call.range == new_call.range
        delta = new_call.range.start.to_i64 - old_call.range.start.to_i64
        file_exps.each do |exp|
          next if shifted.includes?(exp.id)
          if old_call.range.covers?(exp.call_range)
            shift_expansion(exp, file, delta)
            shifted << exp.id
          end
        end
      end
    end

    protected def self.shift_expansion(exp : Expansion, file : FileId, delta : Int64) : Nil
      return if delta == 0
      exp.call_range = shift_range(exp.call_range, delta)
      exp.span_map = exp.span_map.shift_source(file, delta, after: 0_u32)
      exp.mapped_namespaces.map! do |(f, r, tid)|
        f == file ? {f, shift_range(r, delta), tid} : {f, r, tid}
      end
      exp.root_items.each { |it| shift_item_ranges(it, delta) }
    end

    private def self.collect_flat_calls(
      items : Array(Items::Item),
      calls : Array(Items::MacroCall),
      dest : Array(Items::MacroCall),
    ) : Nil
      dest.concat(calls)
      items.each do |it|
        collect_flat_calls(it.children, it.macro_calls, dest) if it.kind.namespace?
      end
    end

    private def self.shift_item_ranges(item : Items::Item, delta : Int64) : Nil
      param_ranges = item.signature.try &.params.map { |p| shift_range(p.range, delta) }
      item.apply_mapped_spans(
        shift_range(item.range, delta),
        shift_range(item.name_range, delta),
        origin: item.origin,
        expansion: item.expansion,
        exact_source: item.exact_source?,
        param_ranges: param_ranges,
      )
      item.children.each { |c| shift_item_ranges(c, delta) }
    end

    private def self.shift_range(range : TextRange, delta : Int64) : TextRange
      s = range.start.to_i64 + delta
      s_u = s < 0 ? 0_u32 : s.to_u32
      e = range.end.to_i64 + delta
      e_u = e < 0 ? 0_u32 : e.to_u32
      TextRange.new(s_u, Math.max(s_u, e_u))
    end

    # -- program-order DFS walk ----------------------------------------------

    private def walk_file(file : FileId) : Nil
      return unless @visited.add?(file)
      tree = @file_tree.call(file) || return
      walk_scope(
        file: file,
        ns: DefMap::PROGRAM,
        items: tree.items,
        requires: tree.requires,
        top_mixins: tree.mixins,
        includes: nil,
        include_orders: nil,
        extends: nil,
        extend_orders: nil,
        macro_calls: tree.macro_calls,
        owner_site: nil,
        depth: 0,
        parent_span_map: nil,
        parent_tree: nil,
        exp: nil,
        raw_ranges: nil,
        item_files: nil,
      )
    end

    private def walk_scope(
      *,
      file : FileId,
      ns : TypeId,
      items : Array(Items::Item),
      requires : Array(Items::Require)?,
      top_mixins : Array(Items::TopLevelMixin)?,
      includes : Array(String)?,
      include_orders : Array(UInt32)?,
      extends : Array(String)?,
      extend_orders : Array(UInt32)?,
      macro_calls : Array(Items::MacroCall),
      owner_site : Site?,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      parent_tree : Syntax::Tree?,
      exp : Expansion?,
      raw_ranges : Hash(UInt64, TextRange)?,
      item_files : Hash(UInt64, FileId)?,
    ) : Nil
      r_len = requires ? requires.size : 0
      m_len = top_mixins ? top_mixins.size : 0
      i_len = includes ? includes.size : 0
      e_len = extends ? extends.size : 0
      c_len = macro_calls.size
      t_len = items.size

      # Fast path: plain declaration list with no requires, mixins, or macro calls.
      if r_len == 0 && m_len == 0 && i_len == 0 && e_len == 0 && c_len == 0
        items.each do |item|
          process_item(item, file, ns, depth, parent_span_map, parent_tree, exp, raw_ranges, item_files)
        end
        return
      end

      ri = 0
      mi = 0
      ii = 0
      ei = 0
      ci = 0
      ti = 0
      shadowed_level2 : Hash(UInt32, TextRange)? = nil

      loop do
        best_ord = UInt32::MAX
        best_kind = 0 # 1=req, 2=top_mixin, 3=inc, 4=ext, 5=call, 6=item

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
        if ii < i_len
          o = include_orders.try(&.[ii]?) || 0_u32
          if o < best_ord || best_kind == 0
            best_ord = o
            best_kind = 3
          end
        end
        if ei < e_len
          o = extend_orders.try(&.[ei]?) || 0_u32
          if o < best_ord || best_kind == 0
            best_ord = o
            best_kind = 4
          end
        end
        if ci < c_len
          o = macro_calls[ci].order
          if o < best_ord || best_kind == 0
            best_ord = o
            best_kind = 5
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
          process_require(req, file, ns)
        when 2
          m = top_mixins.not_nil![mi]
          mi += 1
          process_top_mixin(m, file, ns, parent_span_map)
        when 3
          inc = includes.not_nil![ii]
          ii += 1
          @def_map.add_include(ns, inc, owner_site.not_nil!)
        when 4
          ext = extends.not_nil![ei]
          ei += 1
          @def_map.add_extend(ns, ext, owner_site.not_nil!)
        when 5
          call = macro_calls[ci]
          ci += 1
          if shadowed_range = process_macro_call(call, file, ns, depth, parent_span_map, parent_tree)
            (shadowed_level2 ||= {} of UInt32 => TextRange)[call.order] = shadowed_range
          end
        when 6
          item = items[ti]
          ti += 1
          if shadowed = shadowed_level2.try(&.[item.order]?)
            check_range = raw_ranges.try(&.[item.object_id]?) || item.range
            next if item.origin.macro? && shadowed.covers?(check_range)
          end
          process_item(item, file, ns, depth, parent_span_map, parent_tree, exp, raw_ranges, item_files)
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
      else
        @def_map.add_include(ns, m.path, site)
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
    ) : Nil
      return if Items::Cond.all(item.conditions, @flags) == false

      item_file = item_files.try(&.[item.object_id]?) || file
      if item.kind.namespace? || item.kind.alias? || item.kind.type_def?
        target = @def_map.declare_namespace(item_file, item, ns)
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
          includes: item.includes,
          include_orders: item.include_orders,
          extends: item.extends,
          extend_orders: item.extend_orders,
          macro_calls: item.macro_calls,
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
          @known_macro_names << item.name
          if LEVEL2_NAMES.includes?(item.name) && shadows_level2?(item.name, Site.new(item_file, item), ns)
            @shadowed_level2 << item.name
          end
        end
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

    # Returns `call.range` when a `level2` call was shadowed by a user-defined
    # macro (signalling `walk_scope` to skip its pre-lowered Level 2 items).
    private def process_macro_call(
      call : Items::MacroCall,
      file : FileId,
      ns : TypeId,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      parent_tree : Syntax::Tree?,
    ) : TextRange?
      return nil if Items::Cond.all(call.conditions, @flags) == false
      return nil if call.level2 && !@shadowed_level2.includes?(call.name)
      return nil unless @known_macro_names.includes?(call.name)

      real_call_file = if psm = parent_span_map
                         psm.to_source(call.range)[0]
                       else
                         file
                       end

      found = lookup_macro(call, ns, real_call_file) || return nil
      macro_site, macro_owner = found

      if call.level2
        return nil unless shadows_level2?(call.name, macro_site, macro_owner)
        expand_macro_call(call, macro_site, ns, file, depth, parent_span_map, parent_tree)
        return call.range
      end

      expand_macro_call(call, macro_site, ns, file, depth, parent_span_map, parent_tree)
      nil
    end

    # -- macro lookup, visibility, arity, and Level 2 shadowing ---------------

    private def lookup_macro(call : Items::MacroCall, ns : TypeId, call_file : FileId) : {Site, TypeId}?
      if recv = call.receiver
        target = DeclHost.resolve_type(@def_map, recv, ns) || return nil
        ancs = ancestors_with_object(target)
        ancs.each do |anc|
          next unless sites = @def_map[anc].members[call.name]?
          sites.reverse_each do |site|
            next unless site.item.kind.macro? && !site.item.visibility.private?
            return {site, anc} if arity_matches?(site.item, call)
          end
        end
        return nil
      end

      cur = ns.as(TypeId?)
      while c = cur
        ancs = ancestors_with_object(c)
        ancs.each do |anc|
          next unless sites = @def_map[anc].members[call.name]?
          sites.reverse_each do |site|
            next unless site.item.kind.macro?
            if anc == DefMap::PROGRAM && site.item.visibility.private?
              next unless site.file == call_file
            end
            return {site, anc} if arity_matches?(site.item, call)
          end
        end
        cur = @def_map[c].namespace
      end
      nil
    end

    private def ancestors_with_object(id : TypeId) : Array(TypeId)
      ancs = @def_map.ancestors(id)
      kind = @def_map[id].kind
      if (kind.module? || kind.program?) && (obj = @def_map.program.types["Object"]?) && !ancs.includes?(obj)
        ancs = ancs + [obj]
      end
      ancs
    end

    private def shadows_level2?(name : String, macro_site : Site, macro_owner : TypeId) : Bool
      builtin_owner = name == "record" ? (macro_owner == DefMap::PROGRAM) : (@def_map[macro_owner].full_name == "Object")
      return true unless builtin_owner
      return false if @stdlib_file.call(macro_site.file)
      # Non-stdlib stub on Object / PROGRAM (e.g. fake-prelude test fixtures
      # `class Object; macro property(*names, &block); end; end`) with an empty
      # body should keep the Level 2 fast-path.
      macro_node = load_macro_def(macro_site) || return false
      body = macro_node.field(Syntax::Field::Body) || return false
      !body.text.strip.empty?
    end

    # Cheap O(1) arity pre-filter mirroring `Macros::Interpreter#bind`.
    # `&block` parameters are always optional and ignored for rejection.
    private def arity_matches?(macro_item : Items::Item, call : Items::MacroCall) : Bool
      sig = macro_item.signature || return true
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

    private def expand_macro_call(
      call : Items::MacroCall,
      macro_site : Site,
      ns : TypeId,
      call_file : FileId,
      depth : Int32,
      parent_span_map : Macros::SpanMap?,
      parent_tree : Syntax::Tree?,
    ) : Nil
      return if depth >= MAX_DEPTH || @expansion_count >= MAX_EXPANSIONS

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

      if depth == 0 && (cache = @cache)
        if mfp = macro_body_fingerprint(macro_site)
          cache_key = ExpansionCache::Key.new(
            macro_file: macro_site.file,
            macro_fingerprint: mfp,
            call_file: real_call_file,
            call_range: real_call_range,
            call_text_hash: call.text_hash,
            scope_id: ns,
            scope_full_name: @def_map[ns].full_name,
          )
          if hit = cache.lookup(cache_key, @def_map, @flags, @crystal_version, @node_loader)
            return if hit.failed
            text = hit.text
            composed_span_map = hit.span_map
            raw_fingerprint = hit.raw_fingerprint
          end
        end
      end

      if text.nil? || composed_span_map.nil?
        macro_def = load_macro_def(macro_site) || return
        call_node = if pt = parent_tree
                      node_in_tree(pt, call.range)
                    else
                      parse_node_at(call_file, call.range)
                    end
        return unless call_node

        decl_host = DeclHost.new(
          @def_map,
          ns,
          real_call_file,
          flags: @flags,
          crystal_version: @crystal_version,
          node_loader: @node_loader,
        )
        file_str = @file_path.call(real_call_file) || ""
        call_file_arg = parent_span_map ? VIRTUAL_FILE_ID : call_file

        @expansion_count += 1
        res = Macros::Expander.new(decl_host, step_limit: STEP_LIMIT, max_output: MAX_OUTPUT)
          .expand_with_spans(macro_def, call_node, file_str, call_file_arg, macro_site.file)
        unless res.ok?
          if depth == 0 && cache_key && (cache = @cache)
            cache.store(cache_key, ExpansionCache::Entry.new(nil, nil, 0_u64, decl_host.reads, failed: true))
          end
          return
        end

        text = res.text.not_nil!
        span_map = res.span_map.not_nil!
        composed_span_map = parent_span_map ? parent_span_map.compose(span_map, VIRTUAL_FILE_ID) : span_map
        reads = decl_host.reads
      else
        @expansion_count += 1
      end

      exp_tree_cst = @parser.parse(text)
      if exp_tree_cst.has_error?
        if depth == 0 && cache_key && reads && (cache = @cache)
          cache.store(cache_key, ExpansionCache::Entry.new(nil, nil, 0_u64, reads, failed: true))
        end
        return
      end

      child_tree = Items::Lower.lower(exp_tree_cst)
      raw_fingerprint = child_tree.fingerprint

      if depth == 0 && cache_key && reads && (cache = @cache)
        cache.store(cache_key, ExpansionCache::Entry.new(text, composed_span_map, raw_fingerprint, reads))
      end

      exp = @def_map.expansions.add(
        real_call_file,
        real_call_range,
        call.name,
        macro_site,
        text,
        composed_span_map,
        [] of Items::Item,
        raw_fingerprint,
      )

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
        includes: nil,
        include_orders: nil,
        extends: nil,
        extend_orders: nil,
        macro_calls: child_tree.macro_calls,
        owner_site: nil,
        depth: depth + 1,
        parent_span_map: composed_span_map,
        parent_tree: exp_tree_cst,
        exp: exp,
        raw_ranges: raw_ranges,
        item_files: item_files,
      )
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

      item.apply_mapped_spans(
        mapped_range,
        mapped_name_range,
        origin: Items::Origin::Macro,
        expansion: rkind.exact? ? nil : {exp_id, raw_range},
        exact_source: rkind.exact?,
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
      tree = @parser.parse_ranges(text, [range], line_index)
      node_in_tree(tree, range)
    end

    private def node_in_tree(tree : Syntax::Tree, range : TextRange) : Syntax::Node?
      return nil if range.start > range.end || range.end > tree.text.bytesize
      if direct = tree.root.named_children.find { |c| c.range == range }
        return direct
      end
      node = tree.node_at(range.start, range.end, named: true)
      while n = node
        return n if n.range == range && n != tree.root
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
      ns : TypeId,
      old_dest : Array({Items::MacroCall, TypeId}),
      new_dest : Array(Items::MacroCall),
      old_to_new : Hash(UInt64, Items::Item),
    ) : Bool
      return false unless old_items.size == new_items.size && old_scope_calls.size == new_scope_calls.size

      old_scope_calls.each { |c| old_dest << {c, ns} }
      new_dest.concat(new_scope_calls)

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
                                child_ns,
                                old_dest,
                                new_dest,
                                old_to_new,
                              )
        end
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
      old_item.children.each_with_index do |c, i|
        new_item.children[i]?.try { |nc| sync_expansion_refs(c, nc) }
      end
    end
  end
end
