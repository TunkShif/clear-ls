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
  # lifetime of the TypeTable (one DefMap generation). Recursion (a def
  # whose summary is being computed is called again, directly or through
  # other defs) answers Pending for the inner call, so the outer summary
  # is built from the non-recursive paths, like a first fixed-point
  # iteration. Results computed while a recursion was cut are only cached
  # for the outermost def of the cycle (inner ones would keep the cut). Budgets bound nesting depth and total work per Typing.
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

    # Summary of a class-level ivar/cvar initializer expression (`@x = expr`,
    # untyped accessor/record defaults). Keyed separately from defs so
    # generated accessors sharing `range.start` do not collide.
    private record InitKey, file : Int32, start : UInt32, name_start : UInt32, rev : UInt64, self_t : Int32

    alias AnyKey = Key | EKey | InitKey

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
    # Defs summarised per generation before giving up (protects against
    # pathological fan-out in big files; cached entries are free).
    MAX_TOTAL = 20_000
    # Call shapes (argument types, block value) kept per def and receiver;
    # further shapes reuse a coarser one.
    MAX_SHAPES = 16
    # Entries kept in `@cut_cache` before it is dropped wholesale (it holds
    # one entry per distinct (def, ancestors) pair).
    MAX_CUT_ENTRIES = 20_000

    getter computed = 0
    getter hits = 0
    # Summaries recomputed later because a cut or budget made them partial.
    getter uncached = 0
    # Summaries dropped by `#invalidate_file`.
    getter invalidated = 0
    # Cut summaries served from, and stored in, `@cut_cache`.
    getter cut_hits = 0
    getter cut_stored = 0
    @cache = {} of AnyKey => Summary

    # Results computed with a cycle cut, keyed by the key and by the exact
    # stack of summaries above it. A cut result is only valid for the
    # ancestors that were being computed with it: the same def, called
    # again under the same ancestors, calls the same summaries and cuts
    # them at the same places, so it computes the same answer.
    #
    # Without this, a mutual cycle re-walked from each of its call sites
    # recomputes an inner member once per path: `def interpret` in
    # `macros/methods.cr` computed 17,152 summaries for 313 distinct
    # (def, ancestors) pairs (18 s). Bounded by that count.
    @cut_cache = {} of AnyKey => Hash(Array(AnyKey), {Summary, Int32, Set(Read)})

    def size : Int32
      @cache.size
    end

    # Summaries being computed, outermost first.
    @stack = [] of AnyKey
    # Lowest stack level a recursion cut referred to while computing the
    # current summary.
    @lowest_cut = Int32::MAX
    # Distinct live call shapes per (file, item object_id, fact_key, self_t).
    # Maintained as a Set of live Keys and cleaned in `#drop_key` so repeated
    # cut walks and post-edit recomputes never leak toward `MAX_SHAPES`.
    @shapes = {} of { {Int32, UInt64, UInt32}, Int32 } => Set(Key)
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
    # Read sets of the summaries being computed, outermost first.
    @frames = [] of Set(Read)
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
    # unknown type). *compute* infers the body and returns the summary.
    def get(site : Semantics::Site, self_t : TyId, args : Array(TyId), fallback : Array(TyId)? = nil, & : Array(TyId) -> Summary?) : Summary
      def_key = {site.file.value.to_i32, site.item.object_id, def_hash(site), site.item.fact_key}
      # Unknown args carry no information: normalise so shapes are shared.
      args = [] of TyId if args.all? { |a| @table.unknown?(a) }
      # Shape cap per (item, self): each receiver type is its own
      # instance. Over the cap, the caller's coarser *fallback* shape is
      # used, else the unparameterised one. Keyed without the fingerprint,
      # so an edited def keeps the shapes it already spent.
      shape_key = { {def_key[0], def_key[1], def_key[3]}, self_t.value }
      k = key(def_key, self_t, args)
      if !args.empty? && (bucket = @shapes[shape_key]?) && bucket.size >= MAX_SHAPES && !bucket.includes?(k)
        args = fallback.try { |f| f.all? { |a| @table.unknown?(a) } ? nil : f } || [] of TyId
        k = key(def_key, self_t, args)
      end
      res = compute(k) do
        computed = yield args
        (@shapes[shape_key] ||= Set(Key).new) << k unless args.empty?
        computed
      end
      @items[k] = site.item if @cache.has_key?(k) || @cut_cache.has_key?(k)
      res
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
    # `Infer#type_expansion`). Same cache, recursion-cut and budget logic
    # as `get`, keyed by the expansion itself.
    def expansion(text_hash : UInt64, ns : Int32, self_t : TyId, args : Array(TyId), file_id : Int32 = -1, & : -> Summary?) : Summary
      compute({text_hash, ns, self_t.value, args.map(&.value), file_id}) { yield }
    end

    # Summary of a class-level ivar/cvar initializer expression (`@x = expr`,
    # untyped accessor/record defaults). Keyed separately from defs so
    # generated accessors sharing `range.start` do not collide, and cycle-cut
    # via `@stack`.
    def ivar_init(site : Semantics::Site, self_t : TyId, & : -> Summary?) : Summary
      rev = @revision_of.try(&.call(site.file)) || 0_u64
      compute(InitKey.new(site.file.value.to_i32, site.item.range.start, site.item.name_range.start, rev, self_t.value)) { yield }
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
      # Changed defs, from both caches: a def always computed with a cut has
      # no `@cache` entry at all.
      (@cache.each_key.to_a + @cut_cache.each_key.to_a).uniq!.each do |k|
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

    # Cached, cycle-cut, budgeted summary computation shared by `get`
    # (def shapes), `expansion` (macro expansion texts), and `ivar_init`.
    private def compute(k : AnyKey, & : -> Summary?) : Summary
      Cooperative.checkpoint
      @call_computed = 0 if @stack.empty? && @scopes.empty?
      if cached = @cache[k]?
        @hits += 1
        note_read(k)
        return cached
      end
      # Recursive call: contributes nothing to the outer summary (Pending
      # vanishes from unions), like the first iteration of a fixed point.
      if level = @stack.index(k)
        # Every summary between the cycle head and here depends on a cut.
        @lowest_cut = Math.min(@lowest_cut, level)
        note_read(k)
        return Summary.new(@table.pending, [] of TyId)
      end
      # A cut result computed before under exactly these ancestors is the
      # same answer: same def, same ancestors, so the same summaries are
      # called and cut in the same places.
      ctx = @stack.empty? ? nil : @stack.dup
      if ctx && (hit = @cut_cache[k]?.try(&.[ctx]?))
        @cut_hits += 1
        @hits += 1
        @lowest_cut = Math.min(@lowest_cut, hit[1])
        note_read(k)
        return hit[0]
      end
      if @depth >= MAX_DEPTH || @call_computed >= MAX_TOTAL
        # Budget answer: the caller's summary is partial; it may be cached
        # (a deeper chain would only be cut again), but not the whole stack.
        note_read(k)
        return unknown_summary
      end
      @stack << k
      @depth += 1
      @computed += 1
      @call_computed += 1
      level = @stack.size - 1
      saved_cut = @lowest_cut
      @lowest_cut = Int32::MAX
      frame = Set(Read).new
      @frames << frame
      aborted = false
      begin
        result = yield || unknown_summary
      rescue ex : Cooperative::Abort
        # Background work ran out of its slice. Leave the state as the
        # caller found it and let the abort through; nothing is cached.
        aborted = true
        raise ex
      ensure
        @depth -= 1
        @stack.pop
        @frames.pop
        @lowest_cut = saved_cut if aborted
      end
      cut = @lowest_cut
      # The cycle head (cut == level) caches its first-iteration result in
      # the main cache. A result cut through an outer def is only valid for
      # the ancestors it was computed under, so it goes in the context
      # cache (this is the same result the next identical re-walk would
      # recompute).
      if cut >= level
        @cache[k] = result
        @cut_cache.delete(k)
      elsif ctx
        store_cut(k, ctx, result, cut, frame)
      end
      # Recorded for cut summaries too: they are reused, but a cached body
      # result that read one still has to be dropped when an input changes
      # (`#invalidate_file` queues them like any other).
      record(k, frame)
      @lowest_cut = Math.min(saved_cut, cut >= level ? Int32::MAX : cut)
      @uncached += 1 unless cut >= level
      note_read(k)
      result
    end

    # Remembers *k*'s cut result for the ancestors in *ctx*.
    private def store_cut(k : AnyKey, ctx : Array(AnyKey), result : Summary, cut : Int32, frame : Set(Read)) : Nil
      if @cut_cache.size >= MAX_CUT_ENTRIES && !@cut_cache.has_key?(k)
        @cut_cache.each_key do |ck|
          next if @cache.has_key?(ck)
          drop_key_metadata(ck)
        end
        @cut_cache.clear
      end
      per = (@cut_cache[k] ||= Hash(Array(AnyKey), {Summary, Int32, Set(Read)}).new)
      per[ctx] = {result, cut, frame}
      @cut_stored += 1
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
      # A cut result for this key was computed from the same inputs: drop it
      # too, or a later re-walk under those ancestors answers stale.
      @cut_cache.delete(k)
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

    private def key(def_key : {Int32, UInt64, UInt64, UInt32}, self_t : TyId, args : Array(TyId)) : Key
      {def_key[0], def_key[1], def_key[2], def_key[3], self_t.value, args.map(&.value)}
    end
  end
end
