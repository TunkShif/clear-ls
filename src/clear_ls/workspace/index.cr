require "./project"
require "../base/memory"
require "../vfs"
require "../semantics/def_map"
require "../semantics/def_map_builder"
require "../semantics/def_id"
require "./compiler_facts"
require "../cache/store"
require "../cache/local"

module ClearLS::Workspace
  # Item trees for every indexed file, and `DefMap`s over program views.
  #
  # Files come from two sources:
  # - the require closure of the prelude and of every workspace file
  #   (stdlib, shards in `lib/`, required project files);
  # - all `.cr` files under the project root (not in nested projects).
  #
  # A *view* is what one program can see, like the compiler would compile
  # it: the prelude plus the require closure of its root files. The
  # project view's roots are `Project#program_roots` (shard targets, else
  # `src/`); a workspace file outside that closure (a script, a spec) gets
  # a view of its own, so it sees what it requires but nothing else, and
  # the project does not see it. `#def_map` is the project view's map.
  #
  # Only item trees are kept for closed files; syntax trees are dropped
  # after lowering. Open buffers come from the VFS and override disk.
  #
  # DefMaps are rebuilt from item trees when a file of their view changes
  # its item fingerprint, or when a macro has reflected a `def` body in
  # that file and the body text changed. Other edits inside method bodies
  # keep the fingerprint and do not rebuild (`#rebuilds` counts rebuilds).
  class Index
    record Entry,
      path : String,
      items : Items::ItemTree,
      fingerprint : UInt64,
      structural_fingerprint : UInt64,
      requires : Array(String),
      resolved_requires : Hash(String, Array(String)) = {} of String => Array(String)

    # Identifier-like words of each workspace file (not the stdlib or
    # shards), for narrowing reference searches: a file can only refer to
    # `foo` if it contains the word. Hashes keep it small; a collision
    # only adds a candidate file. `StableHash`, so the sets can be cached.
    @words = {} of FileId => Set(UInt64)

    # A program view: root files and the DefMap over their closure.
    class View
      getter roots : Array(FileId)
      property def_map : Semantics::DefMap? = nil
      property files : Set(FileId)? = nil
      # Non-nil while a fiber is cooperatively building this view's DefMap;
      # closing the channel wakes any concurrent waiters.
      property building : Channel(Nil)? = nil

      def initialize(@roots)
      end
    end

    # Raised internally when an edit mutates `ItemTree`s or invalidates views
    # while a `DefMapBuilder#build` is yielded, so the build discards its
    # partial state and retries cleanly.
    private class StaleBuild < Exception
    end

    getter project : Project
    getter rebuilds = 0
    # Persistent item trees of the stdlib and shards, and of everything
    # else (nil: no cache). See design/persistent-cache.md.
    property store : Cache::Store? = nil
    property local : Cache::Local? = nil
    # Library item trees another root's index already has (path → size,
    # mtime, tree): reused while the file is unchanged on disk, so a
    # second root doesn't parse the stdlib again. Read-only during `#load`.
    property seed : Hash(String, {Int64, Int64, Items::ItemTree})? = nil
    @seed_hits = Atomic(Int32).new(0)
    @parsed = Atomic(Int32).new(0)
    @entries = {} of FileId => Entry
    @project_view = View.new([] of FileId)
    # Views of workspace files outside the project's closure, by file.
    @file_views = {} of FileId => View
    # LRU of non-project views with a built DefMap; idle views past
    # `max_non_project_views` have their `def_map` dropped and rebuilt on demand.
    @non_project_lru = [] of View
    property max_non_project_views : Int32 = 4
    @facts = CompilerFacts.new
    # Session-level cache of declaration-level macro expansions across DefMap rebuilds.
    getter expansion_cache = Semantics::ExpansionCache.new
    # Members added from compiler facts in the last built DefMap.
    getter fact_members = 0
    property max_expansions : Int32 = Semantics::DefMapBuilder::MAX_EXPANSIONS
    property max_finished_hooks : Int32 = Semantics::DefMapBuilder::MAX_FINISHED_HOOKS
    property max_expansion_time : Time::Span? = Semantics::DefMapBuilder::MAX_EXPANSION_TIME
    property on_expansion_failure : Proc(Semantics::ExpansionFailure, Nil)? = nil
    property macro_stdout_io : IO? = nil
    property facts_delta : FactsDelta? = nil
    property on_facts_delta : Proc(FactsDelta, Nil)? = nil
    property on_def_map_capped : Proc(Semantics::BuildStats, Nil)? = nil
    # Optional cooperative yield hook invoked periodically during `DefMap`
    # builds (e.g. `LSP::Job.checkpoint` / `Cooperative.checkpoint_now`).
    property on_build_yield : Proc(Nil)? = nil
    property build_yield_interval : Time::Span = Semantics::DefMapBuilder::DEFAULT_YIELD_INTERVAL
    # Incremented on every `ItemTree` mutation or map invalidation so a
    # paused cooperative `DefMapBuilder#build` aborts instead of reading
    # mutated trees or publishing a stale map.
    @tree_generation = 0_u64

    private DANGLING_MEMBER_KEYWORDS = Set{
      "end", "if", "unless", "else", "elsif", "case", "when", "in",
      "while", "until", "begin", "rescue", "ensure", "select",
      "def", "class", "module", "struct", "enum", "lib", "macro",
      "annotation", "fun", "alias", "type", "union",
      "private", "protected", "abstract", "include", "extend", "require",
      "return", "break", "next", "yield", "raise",
    }

    def set_expansion_budgets(max_expansions : Int32, max_expansion_time : Time::Span?) : Nil
      clamped = max_expansions < 0 ? 0 : max_expansions
      finished_hooks = clamped == 0 ? 0 : Math.max(Semantics::DefMapBuilder::MAX_FINISHED_HOOKS, clamped // 10)
      return if @max_expansions == clamped && @max_finished_hooks == finished_hooks && @max_expansion_time == max_expansion_time
      @max_expansions = clamped
      @max_finished_hooks = finished_hooks
      @max_expansion_time = max_expansion_time
      invalidate_maps
    end

    getter facts

    # Replaces the compiler facts; rebuilds the DefMaps when they changed.
    def facts=(facts : CompilerFacts) : Nil
      return if facts == @facts
      @facts = facts
      invalidate_maps
    end

    def initialize(@project : Project, @vfs : VFS)
    end

    # The stdlib's compiler facts (`Compiler::StdlibExport`), shared by
    # the indexes of one stdlib and target. Applied before the entry
    # facts.
    getter stdlib_facts = CompilerFacts.new

    def stdlib_facts=(facts : CompilerFacts) : Nil
      return if facts == @stdlib_facts
      @stdlib_facts = facts
      invalidate_maps
    end

    # The project view's DefMap.
    def def_map : Semantics::DefMap
      loop do
        begin
          return map_of(@project_view)
        rescue StaleBuild
          next
        end
      end
    end

    # The project view's DefMap (built on demand, as `#def_map`) and every
    # other view whose DefMap is already built. Spec and file views are
    # not built just to list symbols.
    def each_built_def_map(& : Semantics::DefMap ->) : Nil
      yield def_map
      each_view do |view|
        next if view.same?(@project_view)
        if map = view.def_map
          yield map
        end
      end
    end

    # DefMap of the view that *file* belongs to.
    def def_map_for(file : FileId) : Semantics::DefMap
      loop do
        begin
          view = view_for(file)
          map = map_of(view)
          if view.same?(@project_view) && !files_of(view).includes?(file)
            return map_of(view_for(file))
          end
          return map
        rescue StaleBuild
          next
        end
      end
    end

    # Already-built DefMap of the view that *file* belongs to, without
    # creating views or building maps.
    def built_def_map_for?(file : FileId) : Semantics::DefMap?
      if (map = @project_view.def_map) && @project_view.files.try(&.includes?(file))
        return map
      end
      entry = @entries[file]? || return @project_view.def_map
      return @library_view.try(&.def_map) if library_path?(entry.path)
      if (group = spec_group(entry))
        return @spec_views[group]?.try(&.def_map)
      end
      if (sv = @support_views[file]?)
        return sv.def_map
      end
      if entry.path.includes?("/spec/")
        @spec_views.each_value do |v|
          if (map = v.def_map) && v.files.try(&.includes?(file))
            return map
          end
        end
      end
      if (fv = @file_views[file]?)
        return fv.def_map
      end
      @nested_views.each_value do |v|
        if (map = v.def_map) && v.files.try(&.includes?(file))
          return map
        end
      end
      nil
    end

    # The project view when *file* is in its closure (or not indexed),
    # else the file's own view.
    def view_for(file : FileId) : View
      if @project_view.def_map.nil? && @entries.has_key?(file)
        roots = view_roots(@project_view)
        # Roots cannot drop out of the closure. For other indexed files,
        # only the actual program walk can resolve macro-generated requires.
        map_of(@project_view) unless roots.empty? || roots.includes?(file)
      end
      return @project_view if files_of(@project_view).includes?(file)
      entry = @entries[file]? || return @project_view
      # A stdlib or shard file outside the project's closure (opened by
      # go-to-definition, or required only by specs): the union view over
      # everything indexed, since such a file is usually part of a larger
      # library program (`spec/context.cr` needs `spec/example.cr`).
      return library_view if library_path?(entry.path)
      if (group = spec_group(entry))
        return spec_view(group)
      end
      # A support file of the specs (`spec/test_project/...`, required by
      # the helper): the spec program it belongs to.
      if (view = spec_view_containing(file, entry))
        return view
      end
      @file_views[file] ||= begin
        # Inside a nested project (its own `shard.yml` below the root):
        # that project's program, else the file alone.
        sub = Project.find_root(entry.path)
        if sub && sub != @project.root && (view = nested_view(sub, file))
          view
        else
          View.new([file])
        end
      end
    end

    @nested_views = {} of String => View
    @library_view : View? = nil
    # Spec programs by (project root, first required file).
    @spec_views = {} of {String, String} => View

    # `crystal spec` compiles every `spec/**/*_spec.cr` of a project as one
    # program. Spec files whose first `require` is the same file (the
    # spec helper) are grouped into one view the same way: they are
    # written to compile together, and one view means one DefMap and one
    # summary cache however many of them are open.
    private def spec_group(entry : Entry) : {String, String}?
      return nil unless entry.path.ends_with?("_spec.cr")
      root = Project.find_root(entry.path) || @project.root
      spec_dir = File.join(root, "spec") + "/"
      return nil unless entry.path.starts_with?(spec_dir)
      first = entry.requires.first?
      return nil unless first
      {root, top_helper(first, spec_dir)}
    end

    # Per-directory helpers usually chain up (`spec/a/b/spec_helper.cr`
    # requires `../spec_helper`): follow first requires while they stay
    # in `spec/` and are named like the helper, so every spec of the
    # project lands in one group.
    private def top_helper(helper : String, spec_dir : String) : String
      seen = Set{helper}
      name = File.basename(helper)
      cur = helper
      while (e = @entries[id_of(cur)]?) && (nxt = e.requires.first?)
        break unless nxt.starts_with?(spec_dir) && File.basename(nxt) == name && seen.add?(nxt)
        cur = nxt
      end
      cur
    end

    private def spec_view_containing(file : FileId, entry : Entry) : View?
      return @support_views[file] if @support_views.has_key?(file)
      @support_views[file] = spec_view_containing_uncached(file, entry)
    end

    private def spec_view_containing_uncached(file : FileId, entry : Entry) : View?
      root = Project.find_root(entry.path) || @project.root
      return nil unless entry.path.starts_with?(File.join(root, "spec") + "/")
      # Build the views of this project's spec groups (cheap: one per
      # helper), then pick the one whose closure has the file.
      helper_groups(root).each do |g|
        v = spec_view(g)
        return v if files_of(v).includes?(file)
      end
      nil
    end

    @helper_groups = {} of String => Array({String, String})
    # File → its spec program, for support files (cleared with the views).
    @support_views = {} of FileId => View?

    private def helper_groups(root : String) : Array({String, String})
      @helper_groups[root] ||= helper_groups_uncached(root)
    end

    private def helper_groups_uncached(root : String) : Array({String, String})
      spec_dir = File.join(root, "spec") + "/"
      groups = Set({String, String}).new
      @entries.each_value do |e|
        next unless e.path.ends_with?("_spec.cr") && e.path.starts_with?(spec_dir)
        g = spec_group(e)
        groups << g if g
      end
      groups.to_a
    end

    private def spec_view(group : {String, String}) : View
      @spec_views[group] ||= begin
        root, helper = group
        spec_dir = File.join(root, "spec") + "/"
        files = [] of FileId
        @entries.each do |id, e|
          next unless e.path.ends_with?("_spec.cr") && e.path.starts_with?(spec_dir)
          first = e.requires.first? || next
          files << id if top_helper(first, spec_dir) == helper && Project.find_root(e.path) == root
        end
        View.new(files.sort_by { |id| @entries[id]?.try(&.path) || "" })
      end
    end

    # Every indexed file (what the old single DefMap covered).
    private def library_view : View
      @library_view ||= begin
        v = View.new([] of FileId)
        v.files = @entries.keys.to_set
        v
      end
    end

    # The program view of the nested project at *root*, when *file* is in
    # its closure. Its files are indexed on first use.
    private def nested_view(root : String, file : FileId) : View?
      view = @nested_views[root] ||= begin
        # The nested project's own resolver stays disk-only.
        nested = Project.new(root, [] of String, nil, nil, @project.target_triple)
        paths = nested.program_roots
        load_missing(paths)
        View.new(paths.map { |p| id_of(p) })
      end
      files_of(view).includes?(file) ? view : nil
    end

    # Files taken from `#seed` / parsed, by `#load` and later loads.
    def seeded : Int32
      @seed_hits.get
    end

    def parsed : Int32
      @parsed.get
    end

    # Item trees of library files not open in an editor, with their size
    # and mtime now (a `#seed` for another root's index).
    def library_trees : Hash(String, {Int64, Int64, Items::ItemTree})
      out = {} of String => {Int64, Int64, Items::ItemTree}
      @entries.each do |id, e|
        next unless library_path?(e.path)
        next if @vfs.open?(@vfs.uri(id))
        info = File.info?(e.path) || next
        out[e.path] = {info.size, Cache::Local.mtime(info), e.items}
      end
      out
    end

    # In the stdlib or a shard (a `CRYSTAL_PATH` entry).
    def library_file?(file : FileId) : Bool
      @entries[file]?.try { |e| library_path?(e.path) } || false
    end

    # In the stdlib (`Project#stdlib_dir`), not a shard.
    def stdlib_file?(file : FileId) : Bool
      dir = @project.stdlib_dir || return false
      @entries[file]?.try { |e| e.path.starts_with?(dir.ends_with?('/') ? dir : dir + "/") } || false
    end

    private def library_path?(path : String) : Bool
      @project.crystal_path.any? { |d| path.starts_with?(d.ends_with?('/') ? d : d + "/") }
    end

    # Files visible in *file*'s view.
    def visible_files(file : FileId) : Set(FileId)
      loop do
        begin
          view = view_for(file)
          if view.same?(@project_view)
            map_of(view)
            view = view_for(file)
          end
          return files_of(view)
        rescue StaleBuild
          next
        end
      end
    end

    private def map_of(view : View) : Semantics::DefMap
      enter_gen = @tree_generation
      loop do
        if existing = view.def_map
          touch_non_project_view(view)
          return existing
        end
        if waiter = view.building
          waiter.receive?
          @on_build_yield.try(&.call)
          raise StaleBuild.new if @tree_generation != enter_gen
          next
        end

        build_gen = @tree_generation
        gate = Channel(Nil).new
        view.building = gate
        built : Semantics::DefMap? = nil
        begin
          @rebuilds += 1
          visible = files_of(view)
          roots = view_roots(view)
          extra = if view == @library_view
                    visible.to_a.sort_by! { |id| @entries[id]?.try(&.path) || "" }
                  else
                    [] of FileId
                  end
          on_yield = if cb = @on_build_yield
                       -> {
                         cb.call
                         raise StaleBuild.new if @tree_generation != build_gen
                       }
                     end
          builder = make_builder(on_yield: on_yield)
          candidate = builder.build(roots, extra)
          raise StaleBuild.new if @tree_generation != build_gen
          if candidate.stats.any_capped?
            @on_def_map_capped.try &.call(candidate.stats)
          end
          if view == @library_view
            unless builder.visited.subset_of?(visible)
              updated = visible.dup
              builder.visited.each { |id| updated << id }
              view.files = updated
              visible = updated
            end
          elsif builder.visited != visible
            # `visited` is the files the walk actually reached. A require that
            # exists only in a false reflection branch stays in the static
            # closure and drops out here. A require emitted by a macro is in
            # `visited` and was missing from that closure. Roots are visited.
            view.files = builder.visited.dup
            visible = view.files.not_nil!
          end
          unless @facts.empty? && @stdlib_facts.empty?
            delta = @facts_delta || (@on_facts_delta ? FactsDelta.new(detailed: false) : nil)
            tree_for = delta ? ->(id : FileId) { @entries[id]?.try(&.items) } : nil
            elapsed = Time.measure do
              file_id = ->(path : String) { @vfs.id_for(VFS.uri_for(path)) }
              @fact_members = @stdlib_facts.apply(candidate, file_id, ->saved_text(String), visible, delta: delta, file_tree: tree_for) +
                              @facts.apply(candidate, file_id, ->saved_text(String), visible, delta: delta, file_tree: tree_for)
            end
            if d = delta
              @on_facts_delta.try &.call(d)
            end
            Log.debug { "applied compiler facts: #{@fact_members} members in #{elapsed.total_milliseconds.round(1)}ms" }
          end
          raise StaleBuild.new if @tree_generation != build_gen
          view.def_map = candidate
          built = candidate
        ensure
          view.building = nil if view.building.same?(gate)
          gate.close
        end
        if map = built
          touch_non_project_view(view)
          return map
        end
      end
    end

    private def touch_non_project_view(view : View) : Nil
      return if view.same?(@project_view) || @max_non_project_views <= 0
      @non_project_lru.delete(view)
      @non_project_lru << view
      evict_idle_views
    end

    # Drops DefMaps of idle (no open editor buffer) non-project views past
    # `max_non_project_views`, oldest first.
    def evict_idle_views : Nil
      return if @max_non_project_views <= 0
      while @non_project_lru.size > @max_non_project_views
        idx = @non_project_lru.index { |v| !view_has_open_file?(v) }
        break unless idx
        evicted = @non_project_lru.delete_at(idx)
        evicted.def_map = nil
      end
    end

    private def view_has_open_file?(view : View) : Bool
      files = view.files || return false
      @vfs.each_open_id do |id|
        return true if files.includes?(id)
      end
      false
    end

    private def view_roots(view : View) : Array(FileId)
      roots = view.roots.empty? ? project_roots : view.roots
      if p = @project.prelude
        pid = id_of(p)
        roots = [pid] + roots.reject { |r| r == pid }
      end
      roots
    end

    private def make_builder(*, on_yield : Proc(Nil)? = nil) : Semantics::DefMapBuilder
      store = @store
      persistent_lookup = if store
                            ->(key : Semantics::ExpansionCache::Key, validator : Array(Semantics::HostRead) -> Bool) do
                              persistent_lookup_expansion(store, key, validator)
                            end
                          end
      persistent_record = if store
                            ->(key : Semantics::ExpansionCache::Key, entry : Semantics::ExpansionCache::Entry) do
                              persistent_record_expansion(store, key, entry)
                            end
                          end
      Semantics::DefMapBuilder.new(
        flags: @project.flags,
        crystal_version: @project.crystal_version,
        cache: @expansion_cache,
        file_tree: ->(id : FileId) { @entries[id]?.try(&.items) },
        file_path: ->(id : FileId) { file_path_for(id) },
        file_text: ->(id : FileId) { current_text(id) },
        resolve_require: ->(req : String, from_path : String) { resolve_require_ids(req, from_path) },
        stdlib_file: ->(id : FileId) { stdlib_file?(id) },
        persistent_lookup: persistent_lookup,
        persistent_record: persistent_record,
        max_expansions: @max_expansions,
        max_finished_hooks: @max_finished_hooks,
        max_expansion_time: @max_expansion_time,
        on_failure: @on_expansion_failure,
        on_yield: on_yield,
        yield_interval: @build_yield_interval,
        stdout_io: @macro_stdout_io,
      )
    end

    private def file_path_for(id : FileId) : String?
      return nil if id == Semantics::DefMapBuilder::VIRTUAL_FILE_ID
      @entries[id]?.try(&.path) || VFS.path_for(@vfs.uri(id))
    end

    private def persistent_lookup_expansion(
      store : Cache::Store,
      key : Semantics::ExpansionCache::Key,
      validator : Array(Semantics::HostRead) -> Bool,
    ) : Semantics::ExpansionCache::Entry?
      macro_path = file_path_for(key.macro_file) || return nil
      call_path = file_path_for(key.call_file) || return nil
      found = store.lookup_expansions(
        macro_path,
        key.macro_range,
        key.macro_fingerprint,
        call_path,
        key.call_range,
        key.call_text_hash,
        key.scope_full_name,
        key.owner_kind,
      ) || return nil

      prefix, variants = found
      virtual = Semantics::DefMapBuilder::VIRTUAL_FILE_ID
      variants.each do |variant|
        host_reads = Array(Semantics::HostRead).new(variant.reads.size)
        variant.reads.each do |r|
          case r.kind
          in .flag?
            name = r.text || next
            host_reads << Semantics::FlagRead.new(name, r.flag_value)
          in .version?
            host_reads << Semantics::VersionRead.new(r.text)
          end
        end
        next unless validator.call(host_reads)

        call_file = (cp = variant.span_map.call_path) ? id_of(prefix + cp) : virtual
        segments = Array(Macros::SpanSegment).new(variant.span_map.segments.size)
        variant.span_map.segments.each do |seg|
          seg_file = (sp = seg.path) ? id_of(prefix + sp) : virtual
          segments << Macros::SpanSegment.new(
            seg.out_start,
            seg.out_end,
            seg_file,
            seg.src_start,
            seg.src_end,
            seg.kind,
            seg.from_yield,
          )
        end
        span_map = Macros::SpanMap.new(call_file, variant.span_map.call_range, segments)
        return Semantics::ExpansionCache::Entry.new(
          variant.text,
          span_map,
          variant.raw_fingerprint,
          host_reads,
          failed: false,
          skipped_file: variant.skipped_file,
          raw_tree: variant.raw_tree,
        )
      end
      nil
    end

    private def persistent_record_expansion(
      store : Cache::Store,
      key : Semantics::ExpansionCache::Key,
      entry : Semantics::ExpansionCache::Entry,
    ) : Nil
      text = entry.text || return
      span_map = entry.span_map || return
      macro_path = file_path_for(key.macro_file) || return
      call_path = file_path_for(key.call_file) || return

      persisted_reads = Array(Cache::PersistedRead).new(entry.reads.size)
      entry.reads.each do |r|
        case r
        when Semantics::FlagRead
          persisted_reads << Cache::PersistedRead.flag(r.name, r.value)
        when Semantics::VersionRead
          persisted_reads << Cache::PersistedRead.version(r.value)
        else
          return
        end
      end

      virtual = Semantics::DefMapBuilder::VIRTUAL_FILE_ID
      sm_call_path = if span_map.call_file == virtual
                       nil
                     else
                       file_path_for(span_map.call_file) || return
                     end
      segments = Array(Cache::PersistedSpanSegment).new(span_map.segments.size)
      span_map.segments.each do |seg|
        seg_path = if seg.file == virtual
                     nil
                   else
                     file_path_for(seg.file) || return
                   end
        segments << Cache::PersistedSpanSegment.new(
          seg.out_start,
          seg.out_end,
          seg_path,
          seg.src_start,
          seg.src_end,
          seg.kind,
          seg.from_yield,
        )
      end

      store.record_expansion(
        macro_path: macro_path,
        macro_range: key.macro_range,
        macro_fingerprint: key.macro_fingerprint,
        call_path: call_path,
        call_range: key.call_range,
        call_text_hash: key.call_text_hash,
        scope_full_name: key.scope_full_name,
        owner_kind: key.owner_kind,
        text: text,
        span_map_call_path: sm_call_path,
        span_map_call_range: span_map.call_range,
        span_map_segments: segments,
        raw_fingerprint: entry.raw_fingerprint,
        skipped_file: entry.skipped_file,
        reads: persisted_reads,
        raw_tree: entry.raw_tree,
      )
    end

    private def current_text(id : FileId) : String?
      if state = @vfs.file?(@vfs.uri(id))
        return state.text
      end
      path = @entries[id]?.try(&.path) || VFS.path_for(@vfs.uri(id)) || return nil
      File.file?(path) ? File.read(path) : nil
    rescue IO::Error | File::Error
      nil
    end

    private def resolve_require_ids(req : String, from_path : String) : Array(FileId)
      paths = @entries[id_of(from_path)]?.try(&.resolved_requires[req]?) ||
              @project.resolver.resolve(req, from_path)
      return [] of FileId if paths.empty?
      missing = paths.reject { |p| @entries.has_key?(id_of(p)) }
      load_missing(missing) unless missing.empty?
      paths.map { |p| id_of(p) }
    end

    # Prelude closure plus the view's roots' closure.
    private def files_of(view : View) : Set(FileId)
      view.files ||= begin
        roots = view.roots.empty? ? project_roots : view.roots
        @project.prelude.try { |p| roots = [id_of(p)] + roots }
        closure(roots)
      end
    end

    private def project_roots : Array(FileId)
      @project.program_roots.map { |p| id_of(p) }
    end

    private def closure(roots : Array(FileId)) : Set(FileId)
      seen = Set(FileId).new
      queue = roots.dup
      while id = queue.pop?
        next unless seen.add?(id)
        @entries[id]?.try &.requires.each { |r| queue << id_of(r) }
      end
      seen
    end

    private def id_of(path : String) : FileId
      @vfs.id_for(VFS.uri_for(path))
    end

    # Drops every DefMap and view closure (declarations or requires
    # changed somewhere).
    private def invalidate_maps : Nil
      @tree_generation &+= 1_u64
      @project_view.def_map = nil
      @project_view.files = nil
      @file_views.clear
      @nested_views.each_value { |v| v.def_map = nil; v.files = nil }
      @library_view = nil
      @spec_views.clear
      @helper_groups.clear
      @support_views.clear
      @non_project_lru.clear
    end

    def entry?(file : FileId) : Entry?
      @entries[file]?
    end

    # Entry of the file at absolute *path*, if indexed.
    def entry_for_path?(path : String) : Entry?
      @entries[@vfs.id_for(VFS.uri_for(path))]?
    end

    def size : Int32
      @entries.size
    end

    def each_entry(& : FileId, Entry ->) : Nil
      @entries.each { |id, e| yield id, e }
    end

    # Where the last `#load` spent its time (wall clock). `index` is the
    # work-queue phase: parse, lower, require resolution and word sets on
    # the workers, entries added on the calling fiber.
    record LoadStats, files : Int32 = 0, walk : Time::Span = Time::Span.zero,
      index : Time::Span = Time::Span.zero, trim : Time::Span = Time::Span.zero,
      total : Time::Span = Time::Span.zero

    getter load_stats = LoadStats.new

    # Which cache layer a file belongs to, and whether it came from it.
    enum Cached
      None
      GlobalHit
      GlobalMiss
      LocalHit
      LocalMiss
    end

    # What a worker produces for one file. `words` is nil for library files
    # (not searched for references). `meta` is set for cache misses (the
    # entry to record).
    record Loaded, path : String, entry : Entry?, words : Set(UInt64)?,
      cached : Cached = Cached::None, meta : Cache::FileMeta? = nil

    # Indexes the prelude closure and workspace files from disk, then their
    # require closure, on *workers* threads. A shared work queue: each
    # file's resolved requires are queued as soon as it is done, so workers
    # never wait for a whole round.
    def load(workers : Int32 = default_workers, on_file : (Int32 -> Nil)? = nil) : Nil
      start = Time.instant
      roots = [] of String
      walk = Time.measure { roots = @project.source_files }
      @project.prelude.try { |p| roots.unshift(p) }
      t = Time.instant
      count = 0
      index_files(roots, workers, keep_open: true) do
        count += 1
        on_file.try &.call(count)
      end
      index = t.elapsed
      invalidate_maps
      trim = Time.measure { ClearLS::Memory.trim } # parse workers' freed trees (see Memory)
      flush_cache
      @load_stats = LoadStats.new(count, walk, index, trim, start.elapsed)
      Log.info { "indexed #{@entries.size} files" }
    end

    # Indexes *roots* and their require closure, skipping files already
    # indexed. With *keep_open*, an open buffer's existing entry wins over
    # the disk text. Yields once per added entry.
    private def index_files(roots : Array(String), workers : Int32, keep_open : Bool, & : ->) : Nil
      seen = Set(String).new
      todo = [] of String
      roots.each { |p| todo << p if seen.add?(p) }
      add = ->(l : Loaded) do
        entry = l.entry || return
        record_cached(l, entry)
        id = @vfs.id_for(VFS.uri_for(l.path))
        # An open buffer is authoritative; keep its entry.
        return if keep_open && @entries[id]? && @vfs.open?(VFS.uri_for(l.path))
        @entries[id] = entry
        if w = l.words
          @words[id] = w
        else
          @words.delete(id)
        end
        entry.requires.each { |r| todo << r if seen.add?(r) && !@entries.has_key?(id_of(r)) }
        nil
      end
      if workers <= 1
        Syntax::Parser.borrow do |parser|
          while path = todo.shift?
            add.call(load_file(parser, path))
            yield
          end
        end
        return
      end

      # Every send happens with fewer than CAPACITY paths in flight, so
      # neither channel's buffer is ever full: no send blocks.
      capacity = 4096
      queue = Channel(String).new(capacity)
      results = Channel(Loaded).new(capacity)
      ctx = Fiber::ExecutionContext::Parallel.new("clear-ls-index", workers)
      workers.times { ctx.spawn { index_worker(queue, results) } }
      in_flight = 0
      loop do
        while in_flight < capacity && (path = todo.shift?)
          queue.send(path)
          in_flight += 1
        end
        break if in_flight == 0
        add.call(results.receive)
        in_flight -= 1
        yield
      end
      queue.close
    end

    # Kept in separate methods on purpose: Crystal closures capture
    # *method-level* variables, so a `parser = ...` local declared anywhere in
    # `index_files` would be one variable shared by every spawned block, i.e.
    # one TSParser used from many threads at once.
    private def index_worker(queue : Channel(String), results : Channel(Loaded)) : Nil
      Syntax::Parser.borrow do |parser|
        while path = queue.receive?
          results.send(load_file(parser, path))
        end
      end
    end

    # Reads, parses and lowers one file, resolves its requires and collects
    # its words. Runs on workers: touches only its arguments and read-only
    # project state (resolver, flags, CRYSTAL_PATH).
    private def load_file(parser : Syntax::Parser, path : String) : Loaded
      if (seed = @seed) && (s = seed[path]?) && library_path?(path)
        info = File.info(path)
        if info.size == s[0] && Cache::Local.mtime(info) == s[1]
          @seed_hits.add(1)
          # Not in the global layer (a path dependency): this root's
          # local cache still records it.
          if @local && !@store.try(&.global?(path))
            meta = Cache::FileMeta.new(path, s[0], s[1], 0_u64)
            return Loaded.new(path, make_entry(path, s[2]), nil, Cached::LocalMiss, meta)
          end
          return Loaded.new(path, make_entry(path, s[2]), nil)
        end
      end
      @parsed.add(1)
      store = @store
      if store && store.global?(path)
        # Global entries are shared between checkouts: unchanged by size
        # and mtime (no read), else validated by content. Stat before
        # reading: a write in between makes the next lookup miss.
        info = File.info(path)
        mtime = Cache::Local.mtime(info)
        if library_path?(path) && (tree = store.lookup_unchanged(path, info.size, mtime))
          @parsed.sub(1)
          return Loaded.new(path, make_entry(path, tree), nil, Cached::GlobalHit)
        end
        text = File.read(path)
        words = library_path?(path) ? nil : Index.words(text)
        hash = StableHash.hash(text)
        if tree = store.lookup(path, text.bytesize.to_i64, hash)
          @parsed.sub(1)
          return Loaded.new(path, make_entry(path, tree), words, Cached::GlobalHit)
        end
        meta = Cache::FileMeta.new(path, text.bytesize.to_i64, mtime, hash)
        return Loaded.new(path, make_entry(path, parse_and_lower(parser, text)), words, Cached::GlobalMiss, meta)
      end
      if local = @local
        # Local entries: size + mtime, so a hit doesn't read the file.
        # Stat before reading: a write in between makes the next lookup miss.
        info = File.info(path)
        if hit = local.lookup(path, info)
          @parsed.sub(1)
          return Loaded.new(path, make_entry(path, hit.tree), hit.words, Cached::LocalHit)
        end
        text = File.read(path)
        words = library_path?(path) ? nil : Index.words(text)
        meta = Cache::FileMeta.new(path, info.size, Cache::Local.mtime(info), 0_u64)
        return Loaded.new(path, make_entry(path, parse_and_lower(parser, text)), words, Cached::LocalMiss, meta)
      end
      text = File.read(path)
      words = library_path?(path) ? nil : Index.words(text)
      Loaded.new(path, make_entry(path, parse_and_lower(parser, text)), words)
    rescue ex : IO::Error | File::Error
      Log.warn { "cannot read #{path}: #{ex.message}" }
      Loaded.new(path, nil, nil)
    rescue ex
      Log.error(exception: ex) { "failed to index #{path}" }
      Loaded.new(path, nil, nil)
    end

    private def parse_and_lower(parser : Syntax::Parser, text : String) : Items::ItemTree
      tree = parser.parse(text)
      begin
        Items::Lower.lower(tree)
      ensure
        tree.dispose
      end
    end

    # Hands a loaded file to its cache layer (indexing fiber only).
    private def record_cached(l : Loaded, entry : Entry) : Nil
      case l.cached
      in .global_miss? then @store.try(&.record(l.path, l.meta.not_nil!, entry.items))
      in .local_miss?  then @local.try(&.record(l.path, l.meta.not_nil!, entry.items, l.words))
      in .local_hit?   then @local.try(&.use(l.path))
      in .global_hit?, .none?
      end
    end

    # Writes cache entries of files indexed since the last flush (after
    # `#load`, and at shutdown for files indexed later).
    def flush_cache : Nil
      @store.try(&.flush)
      @local.try(&.flush)
    end

    # Writes newly persisted depth-0 macro expansion packs (after the
    # initial `#def_map` build).
    def flush_expansion_cache : Nil
      @store.try(&.flush_expansions)
    end

    # Re-lowers an open/changed file from its current VFS state. Returns true
    # when declarations changed (DefMap invalidated).
    def update(state : FileState) : Bool
      update_with_changes(state)[0]
    end

    # Like `#update`, and also returns any plain-`def` in-place changes so
    # `IDE::Typing#invalidate_summaries` can invalidate affected callers
    # without discarding the `Typing`.
    def update_with_changes(state : FileState) : {Bool, Semantics::DefMapBuilder::DefChanges?}
      @tree_generation &+= 1_u64
      # An open buffer with no disk file counts as an existing file for
      # requires: update the resolver's set before this file's own
      # requires are computed, and re-resolve the other entries once the
      # entry is stored (below).
      unsaved_changed = sync_unsaved(state)
      path = VFS.path_for(state.uri) || state.uri
      @words[state.id] = Index.words(state.text) unless library_path?(path)
      items = Items::Lower.lower(state.tree)
      entry = make_entry(path, items)
      old = @entries[state.id]?
      changed = old.nil? || old.fingerprint != entry.fingerprint
      # A reflected def body is not part of the item fingerprint. Compare
      # the tracked source text (ranges moved with the new items) before
      # the positions-only path. Untracked body edits stay on that path.
      if !changed && old && reflected_def_bodies_changed?(state.id, state.text, old.items, items)
        changed = true
      end
      def_changes = nil.as(Semantics::DefMapBuilder::DefChanges?)
      if changed
        if old && !unsaved_changed
          cutoff_changes = Semantics::DefMapBuilder::DefChanges.new
          if try_dangling_member_cutoff(state, path, old, def_changes: cutoff_changes)
            return {false, cutoff_changes.empty? ? nil : cutoff_changes}
          end
          if entry.requires == old.requires &&
             try_early_cutoff(state, path, old, items, entry, def_changes: cutoff_changes)
            return {false, cutoff_changes.empty? ? nil : cutoff_changes}
          end
        end
        @entries[state.id] = entry
        invalidate_maps
        load_missing(entry.requires)
      else
        # Same declarations, possibly moved by a body edit: the DefMap's
        # sites share the old items, so move those (no rebuild).
        old = old.not_nil!
        each_map do |m|
          remap_reflected_def_bodies(m, state.id, old.items, items)
          Semantics::DefMapBuilder.shift_expansions(m, state.id, old.items, items)
        end
        old.items.move_to(items)
        @entries[state.id] = Entry.new(path, old.items, old.fingerprint, old.structural_fingerprint, entry.requires, entry.resolved_requires)
        # The fingerprint covers the require strings, not what they
        # resolve to: new targets (an appeared file, an opened buffer)
        # still invalidate the maps.
        if entry.requires != old.requires
          invalidate_maps
          load_missing(entry.requires)
          changed = true
        else
          each_map(&.positions_changed)
        end
      end
      changed = rerequire_entries || changed if unsaved_changed
      {changed, def_changes}
    end

    # Attempts local early cutoff for edits that changed only macro-call text
    # (e.g. typing inside a `def` body inside a DSL macro block) or only
    # non-macro calls / plain `def`s: updates every live DefMap containing
    # *state.id* in place when safe.
    private def try_early_cutoff(
      state : FileState,
      path : String,
      old : Entry,
      new_items : Items::ItemTree,
      new_entry : Entry,
      *,
      text : String = state.text,
      def_changes : Semantics::DefMapBuilder::DefChanges? = nil,
    ) : Bool
      live_maps = [] of Semantics::DefMap
      each_view do |v|
        map = v.def_map || next
        files = v.files
        next if files && !files.includes?(state.id)
        live_maps << map
      end
      return false if live_maps.empty?

      builder = make_builder
      if old.structural_fingerprint != new_entry.structural_fingerprint
        plans = [] of Semantics::DefMapBuilder::InPlaceDefPlan
        live_maps.each do |map|
          plan = builder.prepare_non_macro_or_def_update(map, state.id, old.items, new_items, text) || return false
          plans << plan
        end
        Semantics::DefMapBuilder.apply_tree_splice(old.items, new_items, plans.first)
        plans.each do |plan|
          Semantics::DefMapBuilder.apply_def_map_plan(plan, def_changes)
          remap_reflected_def_bodies_with_pairs(plan.def_map, state.id, plan.statement_pairs)
        end
        @entries[state.id] = Entry.new(path, old.items, new_entry.fingerprint, new_entry.structural_fingerprint, new_entry.requires, new_entry.resolved_requires)
        return true
      end

      live_maps.each do |map|
        return false unless builder.try_update_in_place(map, state.id, old.items, new_items, text, move_tree: false)
      end

      live_maps.each { |map| remap_reflected_def_bodies(map, state.id, old.items, new_items) }
      old.items.move_to(new_items)
      @entries[state.id] = Entry.new(path, old.items, new_entry.fingerprint, new_entry.structural_fingerprint, new_entry.requires, new_entry.resolved_requires)
      true
    end

    # When an incomplete `.` or `::` at the end of a line before a keyword
    # (`end`, `if`, etc.) causes the parser to swallow the following block
    # boundary, blanks those operators (keeping byte offsets identical) and
    # checks whether declarations are unchanged or pass early cutoff.
    private def try_dangling_member_cutoff(
      state : FileState,
      path : String,
      old : Entry,
      *,
      def_changes : Semantics::DefMapBuilder::DefChanges? = nil,
    ) : Bool
      sanitized = sanitize_dangling_member_access(state.text, state.tree) || return false
      sanitized_items = Syntax::Parser.with_tree(sanitized) { |tree| Items::Lower.lower(tree) }
      sanitized_entry = make_entry(path, sanitized_items)
      return false unless sanitized_entry.requires == old.requires

      if sanitized_entry.fingerprint == old.fingerprint &&
         !reflected_def_bodies_changed?(state.id, state.text, old.items, sanitized_items)
        each_map do |m|
          remap_reflected_def_bodies(m, state.id, old.items, sanitized_items)
          Semantics::DefMapBuilder.shift_expansions(m, state.id, old.items, sanitized_items)
        end
        old.items.move_to(sanitized_items)
        @entries[state.id] = Entry.new(path, old.items, old.fingerprint, old.structural_fingerprint, sanitized_entry.requires, sanitized_entry.resolved_requires)
        each_map(&.positions_changed)
        return true
      end

      try_early_cutoff(state, path, old, sanitized_items, sanitized_entry, text: sanitized, def_changes: def_changes)
    end

    private def sanitize_dangling_member_access(text : String, tree : Syntax::Tree) : String?
      n = text.bytesize
      return nil if n == 0

      edits = [] of {Int32, Int32}
      line_start = 0
      while line_start < n
        line_end = text.byte_index('\n'.ord.to_u8, line_start) || n
        p = line_end - 1
        while p >= line_start && text.byte_at(p).in?('\r'.ord.to_u8, ' '.ord.to_u8, '\t'.ord.to_u8)
          p -= 1
        end
        if p >= line_start
          cand = if text.byte_at(p) == '.'.ord && (p == line_start || text.byte_at(p - 1) != '.'.ord)
                   {p, 1}
                 elsif p > line_start && text.byte_at(p) == ':'.ord && text.byte_at(p - 1) == ':'.ord &&
                       (p - 1 == line_start || text.byte_at(p - 2) != ':'.ord)
                   {p - 1, 2}
                 end
          if cand
            pos, width = cand
            if !protected_syntax_at?(tree, pos, width) &&
               (tree.has_error? || next_token_breaks_structure?(text, line_end))
              edits << cand
            end
          end
        end
        line_start = line_end + 1
      end

      return nil if edits.empty?

      String.new(n) do |buf|
        buf.copy_from(text.to_unsafe, n)
        edits.each do |(pos, width)|
          width.times { |k| buf[pos + k] = ' '.ord.to_u8 }
        end
        {n, n}
      end
    end

    private def protected_syntax_at?(tree : Syntax::Tree, pos : Int32, width : Int32) : Bool
      node = tree.root.descendant(pos.to_u32, (pos + width).to_u32)
      while n = node
        case n.kind
        when .string_node?, .heredoc_body?, .regex_node?, .command?, .symbol_node?,
             .char_node?, .comment?, .macro_def?, .macro_expression?,
             .macro_statement?, .macro_for?, .macro_if?, .macro_unless?,
             .macro_begin?, .macro_content?, .macro_verbatim?
          return true
        end
        node = n.parent
      end
      false
    end

    private def next_token_breaks_structure?(text : String, line_end : Int32) : Bool
      n = text.bytesize
      j = line_end < n ? line_end + 1 : line_end
      while j < n
        b = text.byte_at(j)
        if b.in?(' '.ord.to_u8, '\t'.ord.to_u8, '\r'.ord.to_u8, '\n'.ord.to_u8)
          j += 1
        elsif b == '#'.ord
          nl = text.byte_index('\n'.ord.to_u8, j)
          j = nl ? nl + 1 : n
        else
          break
        end
      end
      return true if j >= n
      return true if text.byte_at(j) == '@'.ord
      word_start = j
      while j < n
        ch = text.byte_at(j)
        break unless (ch >= 'a'.ord && ch <= 'z'.ord) ||
                     (ch >= 'A'.ord && ch <= 'Z'.ord) ||
                     (ch >= '0'.ord && ch <= '9'.ord) ||
                     ch == '_'.ord
        j += 1
      end
      return false if j == word_start
      DANGLING_MEMBER_KEYWORDS.includes?(text.byte_slice(word_start, j - word_start))
    end

    # Removes a file (deleted from disk).
    def remove(file : FileId) : Nil
      @tree_generation &+= 1_u64
      @words.delete(file)
      invalidate_maps if @entries.delete(file)
      drop_unsaved(file)
    end

    # Keeps `resolver.unsaved` at the open buffers without a disk file.
    # True when membership changed (callers then re-resolve requires).
    private def sync_unsaved(state : FileState) : Bool
      path = VFS.path_for(state.uri) || return false
      unsaved = @project.resolver.unsaved
      member = state.overlay? && !File.file?(path)
      return false if unsaved.includes?(path) == member
      @project.resolver.unsaved = member ? unsaved.dup.add(path) : unsaved.dup.tap(&.delete(path))
      true
    end

    # *file* (just closed or deleted) is no longer an unsaved buffer.
    private def drop_unsaved(file : FileId) : Nil
      path = VFS.path_for(@vfs.uri(file)) || return
      unsaved = @project.resolver.unsaved
      return unless unsaved.includes?(path)
      @project.resolver.unsaved = unsaved.dup.tap(&.delete(path))
      rerequire_entries
    end

    # Recomputes `Entry#requires` of every workspace file (the resolver's
    # unsaved set changed what requires resolve to). Entries keep their
    # items and fingerprint; new targets are indexed.
    private def rerequire_entries : Bool
      changed = [] of String
      found = false
      @entries.each do |id, e|
        next if library_path?(e.path)
        reqs = [] of String
        resolved = {} of String => Array(String)
        e.items.requires.each do |r|
          next if Items::Cond.all(r.conditions, @project.flags) == false
          targets = @project.resolver.resolve(r.path, e.path)
          resolved[r.path] = targets
          reqs.concat(targets)
        end
        next if reqs == e.requires && resolved == e.resolved_requires
        @entries[id] = Entry.new(e.path, e.items, e.fingerprint, e.structural_fingerprint, reqs, resolved)
        changed.concat(reqs)
        found = true
      end
      return false unless found
      invalidate_maps
      load_missing(changed.uniq)
      true
    end

    WORD = /[A-Za-z_][A-Za-z0-9_]*[?!=]?/

    def self.words(text : String) : Set(UInt64)
      set = Set(UInt64).new
      text.scrub.scan(WORD) { |m| set << StableHash.hash(m[0]) }
      set
    end

    # Workspace files whose text contains *word* (open buffers as edited).
    def files_with_word(word : String) : Array(FileId)
      h = StableHash.hash(word)
      found = [] of FileId
      @words.each { |id, set| found << id if set.includes?(h) }
      found
    end

    # The `DefId` of a site, if its item is still in the index.
    def def_id(site : Semantics::Site) : Semantics::DefId?
      tree = @entries[site.file]?.try(&.items) || return nil
      Semantics::DefId.of(site.file, tree, site.item)
    end

    # The item a `DefId` names, if the file still has it.
    def item(id : Semantics::DefId) : Items::Item?
      @entries[id.file]?.try { |e| id.item_in(e.items) }
    end

    # Views with a built DefMap, by kind (debugging / probes).
    def view_stats : Hash(String, Int32)
      h = Hash(String, Int32).new(0)
      h["project"] += 1 if @project_view.def_map
      @file_views.each_value { |v| h["file"] += 1 if v.def_map }
      @nested_views.each_value { |v| h["nested"] += 1 if v.def_map }
      @spec_views.each_value { |v| h["spec"] += 1 if v.def_map }
      h["library"] += 1 if @library_view.try(&.def_map)
      h
    end

    # Workspace files belonging to the project view or a grouped spec view.
    # Excludes library files and standalone loose files (scripts, probes,
    # fixtures without shard.yml) so background warm-up does not instantiate
    # dozens of single-file DefMaps and IDE::Typings.
    def warmup_files : Array(String)
      proj = files_of(@project_view)
      result = [] of String
      @entries.each do |id, entry|
        next if library_path?(entry.path)
        if proj.includes?(id) || !spec_group(entry).nil? || !spec_view_containing(id, entry).nil?
          result << entry.path
        end
      end
      result
    end

    def memory_stats
      words_total = 0_i64
      @words.each_value { |s| words_total += s.size }
      built = [] of NamedTuple(
        kind: String,
        files: Int32,
        types: Int32,
        member_sites: Int32,
        attached_facts: Int32,
        reflected_def_bodies: Int32,
        constant_values: Int32,
        ancestors_cache: Int32,
        expansions: Int32,
        expansion_cached_trees: Int32,
        expansion_text_bytes: Int64,
      )
      add_view = ->(kind : String, v : View) do
        if m = v.def_map
          ms = m.memory_stats
          built << {
            kind:                   kind,
            files:                  v.files.try(&.size) || 0,
            types:                  ms[:types],
            member_sites:           ms[:member_sites],
            attached_facts:         ms[:attached_facts],
            reflected_def_bodies:   ms[:reflected_def_bodies],
            constant_values:        ms[:constant_values],
            ancestors_cache:        ms[:ancestors_cache],
            expansions:             ms[:expansions],
            expansion_cached_trees: ms[:expansion_cached_trees],
            expansion_text_bytes:   ms[:expansion_text_bytes],
          }
        end
      end
      add_view.call("project", @project_view)
      @spec_views.each_value { |v| add_view.call("spec", v) }
      @file_views.each_value { |v| add_view.call("file", v) }
      @nested_views.each_value { |v| add_view.call("nested", v) }
      @library_view.try { |v| add_view.call("library", v) }

      {
        root:            @project.root,
        entries:         @entries.size,
        words_files:     @words.size,
        words_total:     words_total,
        rebuilds:        @rebuilds,
        view_stats:      view_stats,
        expansion_cache: {
          entries:         @expansion_cache.size,
          total_bytes:     @expansion_cache.total_bytes,
          hits:            @expansion_cache.hits,
          misses:          @expansion_cache.misses,
          persistent_hits: @expansion_cache.persistent_hits,
        },
        built_def_maps: built,
        store_cache:    @store.try(&.memory_stats),
        local_cache:    @local.try(&.memory_stats),
      }
    end

    # Sum of `BuildStats` over every view with a built DefMap. Views whose
    # map is still lazy contribute nothing.
    def def_map_stats : Semantics::BuildStats
      total = Semantics::BuildStats::ZERO
      @project_view.def_map.try { |m| total += m.stats }
      @file_views.each_value { |v| v.def_map.try { |m| total += m.stats } }
      @nested_views.each_value { |v| v.def_map.try { |m| total += m.stats } }
      @spec_views.each_value { |v| v.def_map.try { |m| total += m.stats } }
      @library_view.try(&.def_map).try { |m| total += m.stats }
      total
    end

    # True while *map* is the current DefMap of some view.
    def live_map?(map : Semantics::DefMap) : Bool
      each_map { |m| return true if m.same?(map) }
      false
    end

    # True when a live DefMap reflected a `def` in *file* and that def's
    # source text (at the range it moved to) no longer matches.
    private def reflected_def_bodies_changed?(file : FileId, text : String, old_items : Items::ItemTree, new_items : Items::ItemTree) : Bool
      tracked = {} of TextRange => UInt64
      each_map do |map|
        bodies = map.reflected_def_bodies[file]? || next
        bodies.each { |range, hash| tracked[range] = hash }
      end
      return false if tracked.empty?

      moved = {} of TextRange => TextRange
      old_items.items.each_with_index do |item, i|
        if neu = new_items.items[i]?
          collect_moved_ranges(item, neu, moved)
        end
      end

      tracked.each do |old_range, hash|
        # A yielded def can have a real source range without a corresponding
        # item in the file's tree. Its old offset alone cannot prove it moved
        # to an identical slice.
        new_range = moved[old_range]? || return true
        return true if new_range.end > text.bytesize
        slice = text.byte_slice(new_range.start, new_range.size)
        return true if StableHash.hash(slice) != hash
      end
      false
    end

    # A positions-only edit moves a reflected def without changing its
    # body. The next edit inside that body is matched by the new range.
    private def remap_reflected_def_bodies(map : Semantics::DefMap, file : FileId, old_items : Items::ItemTree, new_items : Items::ItemTree) : Nil
      bodies = map.reflected_def_bodies[file]? || return
      return if bodies.empty?
      moved = {} of TextRange => TextRange
      old_items.items.each_with_index do |item, i|
        if neu = new_items.items[i]?
          collect_moved_ranges(item, neu, moved)
        end
      end
      updated = {} of TextRange => UInt64
      bodies.each do |range, hash|
        updated[moved[range]? || range] = hash
      end
      map.reflected_def_bodies[file] = updated
    end

    private def remap_reflected_def_bodies_with_pairs(
      map : Semantics::DefMap,
      file : FileId,
      pairs : Array({TextRange, TextRange}),
    ) : Nil
      bodies = map.reflected_def_bodies[file]? || return
      return if bodies.empty?
      moved = pairs.to_h
      updated = {} of TextRange => UInt64
      bodies.each do |range, hash|
        updated[moved[range]? || range] = hash
      end
      map.reflected_def_bodies[file] = updated
    end

    private def collect_moved_ranges(old_item : Items::Item, new_item : Items::Item, moved : Hash(TextRange, TextRange)) : Nil
      moved[old_item.range] = new_item.range
      old_item.children.each_with_index do |child, i|
        if neu = new_item.children[i]?
          collect_moved_ranges(child, neu, moved)
        end
      end
    end

    private def each_view(& : View ->) : Nil
      yield @project_view
      @file_views.each_value { |v| yield v }
      @nested_views.each_value { |v| yield v }
      @library_view.try { |v| yield v }
      @spec_views.each_value { |v| yield v }
    end

    private def each_map(& : Semantics::DefMap ->) : Nil
      each_view { |v| v.def_map.try { |m| yield m } }
    end

    # Text of a file as the compiler saw it, unless an open buffer differs
    # (then compiler locations may not match the indexed declarations).
    private def saved_text(path : String) : String?
      return nil unless File.file?(path)
      text = File.read(path)
      if (state = @vfs.file?(VFS.uri_for(path))) && state.overlay? && state.text != text
        return nil
      end
      text
    end

    # Indexes *paths* and, transitively, what they require.
    private def load_missing(paths : Array(String)) : Nil
      missing = paths.reject { |p| @entries.has_key?(id_of(p)) }
      index_files(missing, 1, keep_open: false) { } unless missing.empty?
    end

    private def make_entry(path : String, items : Items::ItemTree) : Entry
      reqs = [] of String
      resolved = {} of String => Array(String)
      items.requires.each do |r|
        next if Items::Cond.all(r.conditions, @project.flags) == false
        targets = @project.resolver.resolve(r.path, path)
        resolved[r.path] = targets
        reqs.concat(targets)
      end
      Entry.new(path, items, items.fingerprint, items.structural_fingerprint, reqs, resolved)
    end

    private def default_workers : Int32
      (System.cpu_count.to_i // 2).clamp(1, 8)
    end
  end
end
