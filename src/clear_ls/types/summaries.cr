require "../base/cooperative"
require "../base/stable_hash"
require "./ty"

module ClearLS::Types
  # On-demand method summaries.
  #
  # The summary of a def for one call shape — (def, self type, argument
  # types) — is the result of inferring the def's body with its
  # unrestricted parameters bound to the argument types: the joined return
  # type and the joined type of each `yield` argument.
  #
  # Summaries are computed when a call needs them and cached for the
  # lifetime of the TypeTable (one DefMap generation). Strongly connected
  # components (direct or mutual recursion) are discovered on the fly via
  # Tarjan SCCs and iterated to a fixed point (`MAX_SCC_ITERS` sweeps over
  # dirty members) before committing all converged cycle members together to
  # `@cache`. Budgets bound nesting depth, SCC size, and total work per scope.
  #
  # # Invalidation
  #
  # A def's summary is keyed on the text of the def itself (its
  # fingerprint), not on the file revision, so editing another def in the
  # same file keeps it. What a summary read besides its own body — the
  # summaries of the defs it calls — is recorded as it is computed
  # (`@reads`), with the reverse edges in `@dependents`. `#invalidate_file`
  # compares each held def's fingerprint with the file's current text and
  # drops the summaries of changed defs together with every summary that
  # read one, transitively.
  class Summaries
    # *with_self*: the receiver of `with x yield` (the block's implicit
    # `self` for calls without a receiver), if any.
    record Summary, returns : TyId, yields : Array(TyId), with_self : TyId? = nil

    # (file, item object id, def fingerprint, fact key, self type, argument
    # types). Keying by `Item#object_id` keeps shifted defs cached across
    # edits when `Item#move_to` updates their ranges in place. The fact key
    # tells apart items that share a location: the members one `{% for %}`
    # generates, and the two overloads of one `delegate`. Other items
    # (source, macro) all use 0; facts use their index + 1 (`Item#fact_key`).
    #
    # The fingerprint is the def's own text (`#def_hash`), not the file
    # revision: a body edit elsewhere in the file keeps this summary.
    alias Key = {Int32, UInt64, UInt64, UInt32, Int32, Array(Int32)}

    # Macro-expansion summaries: (expansion text hash, namespace, self
    # type, caller-local types, caller file). The text is what recursion
    # keys on — a macro expanding to a call of itself (`r(x)` → `r(x)`)
    # cuts to Pending, a growing one (`g([x])` → `g([[x]])`) hits
    # MAX_DEPTH. The file is part of the key because a public wrapper can
    # expand to a top-level `private macro` that differs per file.
    alias EKey = {UInt64, Int32, Int32, Array(Int32), Int32}

    # Summary of a class-level or def-body ivar/cvar initializer expression
    # (`@x = expr`, untyped accessor/record defaults, `Origin::Assigned`).
    # Keyed separately from defs so generated accessors, multi-target
    # assignments, and macro-expanded sites sharing `range.start` do not collide.
    private record InitKey, file : Int32, start : UInt32, name_start : UInt32, fact_key : UInt32, rev : UInt64, self_t : Int32

    alias AnyKey = Key | EKey | InitKey
    alias ShapeKey = { {Int32, UInt64, UInt32}, Int32 }

    # One thing a summary read: the def at `{file, item.object_id}`, the
    # whole file when id is `WHOLE_FILE` (macro expansions and initializer
    # expressions may read anything the file declares), or a called method
    # name when file is `CALL_NAME_FILE` (in-place def additions/edits/removals).
    # Public because `Typing` keeps the read set of each cached body result
    # (`#open_scope`).
    alias Read = {Int32, UInt64}
    private WHOLE_FILE     = UInt64::MAX
    private CALL_NAME_FILE = -1_i32

    # Nesting depth of summaries being computed at once. Results are
    # cached, so depth bounds stack use rather than total work.
    MAX_DEPTH = 12
    # Defs summarised per scope before giving up (protects against
    # pathological fan-out in big files; cached entries are free).
    MAX_TOTAL = 20_000
    # Call shapes (argument types, block value) kept per def and receiver;
    # further shapes reuse a coarser one.
    MAX_SHAPES = 16
    # Maximum fixed-point sweeps and members per Tarjan SCC.
    MAX_SCC_ITERS =   4
    MAX_SCC_SIZE  = 256

    private class SccNode
      getter key : AnyKey
      getter compute_fn : Proc(Summary?)
      property value : Summary
      property version : Int32
      property reads : Set(Read)
      property scc_deps : Hash(AnyKey, Int32)
      getter item : Items::Item?
      getter shape_key : ShapeKey?
      property lowlink : Int32

      def initialize(
        @key : AnyKey,
        @compute_fn : Proc(Summary?),
        @value : Summary,
        @version : Int32,
        @reads : Set(Read),
        @scc_deps : Hash(AnyKey, Int32),
        @item : Items::Item?,
        @shape_key : ShapeKey?,
        @lowlink : Int32,
      )
      end
    end

    getter computed = 0
    getter hits = 0
    # Summaries left uncomputed due to budget cut (retained for stats compatibility).
    getter uncached = 0
    # Summaries dropped by `#invalidate_file`.
    getter invalidated = 0
    # Provisional SCC hits served from `@working` during discovery/fixpoint.
    getter cut_hits = 0
    # Non-root SCC members staged for fixed-point solving.
    getter cut_stored = 0
    # Dirty-member re-evaluations performed inside SCC fixed-point sweeps.
    getter scc_iterations = 0
    @cache = {} of AnyKey => Summary

    def size : Int32
      @cache.size
    end

    # Tarjan SCC discovery stack and per-frame metadata.
    @stack = [] of AnyKey
    @index_of = {} of AnyKey => Int32
    @lowlink = [] of Int32
    # Distinct live call shapes per (file, item object_id, fact_key, self_t).
    # Maintained as a Set of live Keys and cleaned in `#drop_key` so repeated
    # edits never leak toward `MAX_SHAPES`.
    @shapes = {} of ShapeKey => Set(Key)
    @depth = 0
    @call_computed = 0

    # What each cached summary read, transitively: a summary read while
    # computing another is part of its reader's set, so one edit reaches
    # every summary that used it.
    @reads = {} of AnyKey => Set(Read)
    # Reverse of `@reads`: the summaries that read each entry.
    @dependents = {} of Read => Set(AnyKey)
    # `Items::Item` for each cached def key, so `#invalidate_file` reads its
    # current (possibly shifted) range after `Item#move_to`.
    @items = {} of Key => Items::Item
    # Read sets and intra-SCC dependency versions of the summaries being computed.
    @frames = [] of Set(Read)
    @scc_dep_frames = [] of Hash(AnyKey, Int32)
    @scc_members = [] of SccNode
    @working = {} of AnyKey => SccNode
    # Read sets of the callers of `#open_scope` (one body inference), so
    # `Typing` can drop a cached result whose inputs changed.
    @scopes = [] of Set(Read)

    # Current revision of a file (open buffers change without a DefMap
    # rebuild when only bodies are edited).
    alias RevisionOf = Proc(FileId, UInt64)
    property revision_of : RevisionOf? = nil

    # Text fingerprint of *range* in *file* at *rev*: what a def's summary
    # is keyed on. Nil when the range is not plain text of the file (a
    # compiler fact's range is not), so the revision is used instead.
    alias FingerprintOf = Proc(FileId, UInt64, TextRange, UInt64?)
    property fingerprint_of : FingerprintOf? = nil

    def initialize(@table : TypeTable)
    end

    def unknown_summary : Summary
      Summary.new(@table.unknown, [] of TyId)
    end

    # Summary of the def at *site* for *self_t* and *args* (one type per
    # parameter position of the def; unknown entries leave the declared or
    # unknown type). *omitted* lists signature parameter indices that were
    # omitted at the call site and have defaults, encoded as `OMITTED_ARG`
    # in `Key[5]` so omitted defaults never alias passed `Unknown` arguments.
    # *block* infers the body and returns the summary.
    OMITTED_ARG = -1_i32

    def get(
      site : Semantics::Site,
      self_t : TyId,
      args : Array(TyId),
      fallback : Array(TyId)? = nil,
      omitted : Array(Int32)? = nil,
      fallback_omitted : Array(Int32)? = nil,
      &block : (Array(TyId), Array(Int32)?) -> Summary?
    ) : Summary
      def_key = {site.file.value.to_i32, site.item.object_id, def_hash(site), site.item.fact_key}
      eff_omitted = omitted && !omitted.empty? ? omitted : nil
      # Unknown args carry no information unless some defaulted param was omitted.
      args = [] of TyId if eff_omitted.nil? && args.all? { |a| @table.unknown?(a) }
      # Shape cap per (item, self): each receiver type is its own
      # instance. Over the cap, the caller's coarser *fallback* shape is
      # used, else the unparameterised one. Keyed without the fingerprint,
      # so an edited def keeps the shapes it already spent.
      shape_key = { {def_key[0], def_key[1], def_key[3]}, self_t.value }
      k = key(def_key, self_t, args, eff_omitted)
      if (!args.empty? || eff_omitted) && (bucket = @shapes[shape_key]?) && bucket.size >= MAX_SHAPES && !bucket.includes?(k)
        eff_omitted = fallback_omitted && !fallback_omitted.empty? ? fallback_omitted : nil
        args = fallback.try { |f| eff_omitted.nil? && f.all? { |a| @table.unknown?(a) } ? nil : f } || [] of TyId
        k = key(def_key, self_t, args, eff_omitted)
      end
      compute(k, item: site.item, shape_key: (args.empty? && eff_omitted.nil?) ? nil : shape_key) do
        block.call(args, eff_omitted)
      end
    end

    # Fingerprint of the def at *site*: its own text, or the file revision
    # when the range is not text of the file (compiler facts, synthesized
    # defs).
    private def def_hash(site : Semantics::Site) : UInt64
      rev = @revision_of.try(&.call(site.file)) || 0_u64
      if fp = @fingerprint_of
        return fp.call(site.file, rev, site.item.range) || rev
      end
      rev
    end

    # Summary of a macro expansion typed as a synthetic def (see
    # `Infer#type_expansion`). Same cache, SCC fixed point and budget logic
    # as `get`, keyed by the expansion itself.
    def expansion(text_hash : UInt64, ns : Int32, self_t : TyId, args : Array(TyId), file_id : Int32 = -1, &block : -> Summary?) : Summary
      compute({text_hash, ns, self_t.value, args.map(&.value), file_id}) { block.call }
    end

    # Summary of a class-level ivar/cvar initializer expression (`@x = expr`,
    # untyped accessor/record defaults). Keyed separately from defs so
    # generated accessors sharing `range.start` do not collide, and solved
    # via the same Tarjan SCC engine.
    def ivar_init(site : Semantics::Site, self_t : TyId, &block : -> Summary?) : Summary
      rev = @revision_of.try(&.call(site.file)) || 0_u64
      compute(InitKey.new(site.file.value.to_i32, site.item.range.start, site.item.name_range.start, site.item.fact_key, rev, self_t.value)) { block.call }
    end

    # Drops the summaries of the defs of *file* whose text changed (or whose
    # items were removed in place), summaries whose called method names
    # were modified in place, and every summary that read one of them,
    # transitively. Call after `Index#update` so unchanged shifted defs keep
    # their summaries. Returns every read it dropped, so a caller holding a
    # result built from those summaries (`Typing#@results`) can drop it too.
    def invalidate_file(
      file : FileId,
      removed_items : Enumerable(UInt64)? = nil,
      changed_names : Enumerable(String)? = nil,
    ) : Set(Read)
      fid = file.value.to_i32
      rev = @revision_of.try(&.call(file)) || 0_u64
      removed_set = removed_items.try(&.to_set)
      seeds = Set(Read).new
      gone = [] of AnyKey
      @cache.each_key.to_a.each do |k|
        case k
        when Key
          next unless k[0] == fid
          if removed_set && removed_set.includes?(k[1])
            gone << k
            seeds << {fid, k[1]}
            next
          end
          item = @items[k]?
          fresh = item.try { |it| @fingerprint_of.try(&.call(file, rev, it.range)) }
          if item.nil? || fresh.nil? || fresh != k[2]
            # A keyed entry whose text changed can never be hit again: drop
            # it, and drop every summary that read it.
            gone << k
            seeds << {fid, k[1]}
          end
        when InitKey
          gone << k if k.file == fid
        when EKey
          gone << k if k[4] == fid
        end
      end
      removed_items.try &.each do |oid|
        r = {fid, oid}
        seeds << r if @dependents.has_key?(r)
      end
      changed_names.try &.each do |name|
        seeds << {CALL_NAME_FILE, StableHash.hash(name)}
        seeds << {CALL_NAME_FILE, StableHash.hash("new")} if name == "initialize"
      end
      # Expansions and initializers may read anything the file declares, so
      # every summary that read this file as a whole is stale too.
      seeds << {fid, WHOLE_FILE} if @dependents.has_key?({fid, WHOLE_FILE})
      queue = Deque(Read).new
      seeds.each { |r| queue << r }
      gone.each { |k| drop_key(k, queue) }
      drain(queue)
    end

    # Runs one body inference and returns what summaries it read. A caller
    # that caches the result passes the set to `#invalidate_file`'s answer
    # later: a result that read a dropped summary is stale.
    def open_scope(& : -> T) : {T, Set(Read)} forall T
      @call_computed = 0 if @scopes.empty? && @stack.empty?
      scope = Set(Read).new
      @scopes << scope
      begin
        result = yield
      ensure
        @scopes.pop
      end
      {result, scope}
    end

    # Records that the active summary or body inference looked up calls named
    # *name* so in-place def additions, signature edits, or removals can
    # invalidate affected callers without dropping unrelated caches.
    def note_call_name(name : String) : Nil
      reader = @frames.last? || @scopes.last?
      return unless reader
      reader << {CALL_NAME_FILE, StableHash.hash(name)}
    end

    # Cached, Tarjan-SCC fixed-point, budgeted summary computation shared by
    # `get` (def shapes), `expansion` (macro expansion texts), and `ivar_init`.
    private def compute(
      k : AnyKey,
      *,
      item : Items::Item? = nil,
      shape_key : ShapeKey? = nil,
      &block : -> Summary?
    ) : Summary
      Cooperative.checkpoint
      @call_computed = 0 if @stack.empty? && @scopes.empty?
      if cached = @cache[k]?
        @hits += 1
        note_read(k)
        return cached
      end
      # Active/provisional SCC hit: return the node's current provisional value
      # (Pending on initial visit, converged value after earlier passes) and
      # update Tarjan lowlink + intra-SCC dependency version.
      if w = @working[k]?
        unless @lowlink.empty?
          @lowlink[-1] = Math.min(@lowlink[-1], @index_of[k]? || w.lowlink)
        end
        note_scc_dep(k, w.version)
        note_read(k)
        @cut_hits += 1
        @hits += 1
        return w.value
      end
      if @depth >= MAX_DEPTH || @call_computed >= MAX_TOTAL
        note_read(k)
        return unknown_summary
      end

      level = @stack.size
      scc_base = @scc_members.size
      pending = Summary.new(@table.pending, [] of TyId)
      node = SccNode.new(k, block, pending, 0, Set(Read).new, {} of AnyKey => Int32, item, shape_key, level)
      @working[k] = node
      if sk = shape_key
        (@shapes[sk] ||= Set(Key).new) << k if k.is_a?(Key)
      end

      @stack << k
      @index_of[k] = level
      @lowlink << level
      @depth += 1
      @computed += 1
      @call_computed += 1
      frame = Set(Read).new
      dep_frame = {} of AnyKey => Int32
      @frames << frame
      @scc_dep_frames << dep_frame
      pushed_frames = true
      aborted = false

      begin
        result = block.call || unknown_summary
        @frames.pop
        @scc_dep_frames.pop
        pushed_frames = false

        if result != pending
          node.value = result
          node.version = 1
        end
        node.reads = frame
        node.scc_deps = dep_frame
        my_low = @lowlink[-1]
        node.lowlink = my_low

        if my_low == level
          if @scc_members.size == scc_base && dep_frame.empty?
            commit_node(node)
          else
            scc = @scc_members.pop(@scc_members.size - scc_base)
            scc << node
            unless solve_scc(scc, level, scc_base)
              cur_low = @lowlink[-1]
              scc.each do |m|
                m.lowlink = cur_low
                @scc_members << m
              end
              @cut_stored += scc.size
              @lowlink[-2] = Math.min(@lowlink[-2], cur_low) if @lowlink.size >= 2
            end
          end
        else
          @scc_members << node
          @cut_stored += 1
          @lowlink[-2] = Math.min(@lowlink[-2], my_low) if @lowlink.size >= 2
        end
      rescue ex : Cooperative::Abort
        aborted = true
        raise ex
      ensure
        if pushed_frames
          @frames.pop
          @scc_dep_frames.pop
        end
        @depth -= 1
        @stack.pop
        @index_of.delete(k)
        @lowlink.pop
        rollback_scc(scc_base, node) if aborted
      end

      note_read(k)
      if w_after = @working[k]?
        note_scc_dep(k, w_after.version)
      end
      node.value
    end

    # Runs dirty-version fixed-point sweeps over an identified SCC at
    # *root_level*. Returns `false` if a sweep discovers a new back-edge above
    # *root_level* (meaning the SCC must merge into that outer ancestor's SCC).
    private def solve_scc(scc : Array(SccNode), root_level : Int32, scc_base : Int32) : Bool
      scc.each { |m| m.lowlink = root_level }
      iters = 0
      while iters < MAX_SCC_ITERS && scc.size <= MAX_SCC_SIZE && @call_computed < MAX_TOTAL
        any_dirty = false
        i = 0
        while i < scc.size
          break if @call_computed >= MAX_TOTAL
          m = scc[i]
          i += 1
          next unless node_dirty?(m)
          any_dirty = true

          frame = Set(Read).new
          dep_frame = {} of AnyKey => Int32
          @frames << frame
          @scc_dep_frames << dep_frame
          @computed += 1
          @call_computed += 1
          @scc_iterations += 1
          new_val = begin
            m.compute_fn.call || unknown_summary
          rescue ex : Cooperative::Abort
            while @scc_members.size > scc_base
              rollback_node(@scc_members.pop)
            end
            rollback_nodes(scc)
            raise ex
          ensure
            @frames.pop
            @scc_dep_frames.pop
          end

          while @scc_members.size > scc_base
            absorbed = @scc_members.pop
            absorbed.lowlink = root_level
            scc << absorbed
          end

          if new_val != m.value
            m.value = new_val
            m.version += 1
          end
          m.reads = frame
          m.scc_deps = dep_frame
          return false if @lowlink[-1] < root_level
        end
        break unless any_dirty
        iters += 1
      end

      scc.each { |m| commit_node(m) }
      true
    end

    private def node_dirty?(node : SccNode) : Bool
      node.scc_deps.any? do |dep_k, seen_ver|
        @working[dep_k]?.try { |w| w.version != seen_ver } || false
      end
    end

    private def note_scc_dep(k : AnyKey, version : Int32) : Nil
      df = @scc_dep_frames.last? || return
      if existing = df[k]?
        df[k] = version if version < existing
      else
        df[k] = version
      end
    end

    private def commit_node(node : SccNode) : Nil
      @working.delete(node.key)
      @cache[node.key] = node.value
      if (k = node.key).is_a?(Key) && (it = node.item)
        @items[k] = it
      end
      record(node.key, node.reads)
    end

    private def rollback_node(node : SccNode) : Nil
      return unless @working.delete(node.key)
      drop_key_metadata(node.key) unless @cache.has_key?(node.key)
    end

    private def rollback_nodes(nodes : Array(SccNode)) : Nil
      nodes.each { |n| rollback_node(n) }
    end

    private def rollback_scc(scc_base : Int32, node : SccNode) : Nil
      while @scc_members.size > scc_base
        rollback_node(@scc_members.pop)
      end
      rollback_node(node)
    end

    # Records that the innermost reader (the summary being computed, else
    # the `#open_scope` body inference) read *k*. Only the direct read is
    # recorded: `#drain` follows the reverse edges transitively.
    private def note_read(k : AnyKey) : Nil
      reader = @frames.last? || @scopes.last?
      return unless reader
      read_of(k).try { |r| reader << r }
    end

    # Remembers what *k*'s summary read, and `k` joins each one's dependents.
    private def record(k : AnyKey, frame : Set(Read)) : Nil
      @reads[k] = frame
      frame.each { |r| (@dependents[r] ||= Set(AnyKey).new) << k }
    end

    # What a summary key is read as: a def by position, or a whole file.
    private def read_of(k : AnyKey) : Read?
      case k
      when Key
        {k[0], k[1]}
      when InitKey
        {k.file, WHOLE_FILE}
      when EKey
        file = k[4]
        file < 0 ? nil : {file, WHOLE_FILE}
      end
    end

    # Drops the summaries that read each read in *queue*, and theirs, until
    # no summary reading a dropped one is left. Returns every read dropped,
    # seeds included.
    private def drain(queue : Deque(Read)) : Set(Read)
      seen = Set(Read).new
      while r = queue.shift?
        next unless seen.add?(r)
        deps = @dependents.delete(r)
        next unless deps
        deps.each { |k| drop_key(k, queue) }
      end
      seen
    end

    # Forgets one summary: its cache entry, its reads, and its place in the
    # dependents of each read. Its own readers are queued whether or not it
    # was cached: a cut summary is not cached, but summaries were built on
    # it and must not survive its inputs changing.
    private def drop_key(k : AnyKey, queue : Deque(Read)) : Nil
      if inputs = @reads.delete(k)
        inputs.each do |r|
          if set = @dependents[r]?
            set.delete(k)
            @dependents.delete(r) if set.empty?
          end
        end
      end
      drop_key_metadata(k)
      @invalidated += 1 if @cache.delete(k)
      read_of(k).try { |r| queue << r }
    end

    private def drop_key_metadata(k : AnyKey) : Nil
      return unless k.is_a?(Key)
      @items.delete(k)
      shape_key = { {k[0], k[1], k[3]}, k[4] }
      if bucket = @shapes[shape_key]?
        bucket.delete(k)
        @shapes.delete(shape_key) if bucket.empty?
      end
    end

    private def key(def_key : {Int32, UInt64, UInt64, UInt32}, self_t : TyId, args : Array(TyId), omitted : Array(Int32)? = nil) : Key
      encoded = args.map(&.value)
      omitted.try &.each do |i|
        encoded[i] = OMITTED_ARG if i < encoded.size
      end
      {def_key[0], def_key[1], def_key[2], def_key[3], self_t.value, encoded}
    end
  end
end
