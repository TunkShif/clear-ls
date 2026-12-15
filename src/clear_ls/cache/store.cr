require "yaml"
require "./pack"
require "./facts"

module ClearLS::Cache
  # The global cache layer: item trees of the stdlib and of shards in
  # `lib/`, shared by every project (design/persistent-cache.md).
  #
  # One pack per stdlib (`stdlib-<crystal version>-<path digest>`) and per
  # shard version (`shard-<name>-<version>`). An entry is used only when
  # the file's size and content hash match, so a patched file in `lib/`
  # is re-parsed (and not written back: the pristine entry stays shared).
  # Entries also keep the mtime of the checkout that wrote them: while
  # size and mtime match, the file isn't read (`#lookup_unchanged`).
  # Other checkouts of a shard (and touched files) are checked by
  # content; entries aren't re-stamped, or two checkouts would rewrite
  # the pack on alternating starts.
  #
  # Packs are read before indexing starts; `#lookup` is then read-only
  # and safe to call from index workers. `#record` and `#flush` run on the
  # indexing fiber.
  #
  # Also the stdlib's compiler facts (`stdlib-facts-<stdlib key>-<target>`,
  # `Compiler::StdlibExport`): an exception to "facts stay in the local
  # layer", because that program has no project code.
  class Store
    # Days without use after which a pack is deleted by `#flush`.
    EVICT_AFTER = 30.days

    MAX_EXPANSION_ENTRIES  = 4096
    MAX_EXPANSION_BYTES    = 16 * 1024 * 1024
    MAX_EXPANSION_VARIANTS = 4

    getter dir : String
    getter hits = 0
    getter misses = 0
    # Hits by size and mtime (included in `hits`).
    getter unchanged_hits = 0

    # A stdlib/shard directory and the pack its files go to.
    private record Area, prefix : String, key : String, kind : PackKind

    @areas = [] of Area
    @packs = {} of String => Pack?
    # New entries per pack key: relative path → (meta, tree).
    @added = {} of String => Hash(String, {FileMeta, Items::ItemTree})
    @hit_count = Atomic(Int32).new(0)
    @miss_count = Atomic(Int32).new(0)
    @unchanged_count = Atomic(Int32).new(0)
    # Lazily loaded persistent expansion packs per area key.
    @expansion_packs = {} of String => Hash(PersistedExpansionKey, Array(PersistedExpansionEntry))
    @expansion_packs_loaded = Set(String).new
    @expansion_pack_counts = Hash(String, Int32).new(0)
    @expansion_pack_bytes = Hash(String, Int64).new(0_i64)
    @expansions_dirty = Set(String).new
    @expansions_touched = Set(String).new

    def initialize(@dir : String, stdlib_dir : String?, crystal_version : String?, project_root : String)
      if stdlib_dir && Dir.exists?(stdlib_dir)
        real = File.realpath(stdlib_dir)
        digest = StableHash.hash(real).to_s(16)
        @areas << Area.new(dir_prefix(stdlib_dir), "stdlib-#{crystal_version || "unknown"}-#{digest}", PackKind::Stdlib)
      end
      Store.shards(project_root).each do |name, version|
        @areas << Area.new(dir_prefix(File.join(project_root, "lib", name)), "shard-#{name}-#{version}", PackKind::Shard)
      end
      @areas.each { |a| @packs[a.key] = read_pack(a) }
    end

    # Default directory: `CLEAR_LS_CACHE_DIR`, else the platform's cache
    # directory plus `clear-ls`.
    def self.default_dir : String
      if dir = ENV["CLEAR_LS_CACHE_DIR"]?.presence
        return dir
      end
      {% if flag?(:darwin) %}
        File.join(Path.home.to_s, "Library", "Caches", "clear-ls")
      {% elsif flag?(:win32) %}
        File.join(ENV["LOCALAPPDATA"]? || Path.home.to_s, "clear-ls")
      {% else %}
        base = ENV["XDG_CACHE_HOME"]?.presence || File.join(Path.home.to_s, ".cache")
        File.join(base, "clear-ls")
      {% end %}
    end

    # Shards installed from a source with a version (`lib/.shards.info`),
    # skipping path dependencies (symlinked into `lib/`: they change like
    # project code and belong to the project layer).
    def self.shards(root : String) : Hash(String, String)
      info = File.join(root, "lib", ".shards.info")
      result = {} of String => String
      return result unless File.file?(info)
      shards = YAML.parse(File.read(info))["shards"]?.try(&.as_h?) || return result
      shards.each do |name, spec|
        name = name.as_s? || next
        version = spec["version"]?.try(&.as_s?) || next
        next if spec["path"]?
        dir = File.join(root, "lib", name)
        next if File.symlink?(dir) || !Dir.exists?(dir)
        result[name] = version
      end
      result
    rescue YAML::ParseException | File::Error
      {} of String => String
    end

    # Pack keys of this project's stdlib and shards (and of its stdlib
    # facts when read or written).
    def pack_keys : Array(String)
      @areas.map(&.key) + @facts_keys.to_a
    end

    @facts_keys = Set(String).new

    # Key of the stdlib facts pack for *target*; nil without a stdlib.
    def stdlib_facts_key(target : String) : String?
      @areas.find(&.kind.stdlib?).try { |a| "#{a.key.sub("stdlib-", "stdlib-facts-")}-#{target}" }
    end

    # The stdlib's compiler facts for *target*, if a pack has them.
    def read_stdlib_facts(target : String) : Workspace::CompilerFacts?
      key = stdlib_facts_key(target) || return nil
      path = pack_path(key)
      return nil unless File.file?(path)
      pack = Pack.read(path)
      unless pack.build_key == Cache.build_key && pack.key == key && pack.kind.facts?
        Log.info { "cache: #{key} written by #{pack.build_key}, ignored" }
        return nil
      end
      facts = pack.payload("stdlib").try { |r| Cache.read_facts(r) } || return nil
      @facts_keys << key
      File.touch(path) rescue nil
      facts
    rescue ex : FormatError
      Log.warn { "cache: #{path}: #{ex.message}, ignored" }
      nil
    end

    # Stores the stdlib's facts for *target* (atomically). Errors are
    # logged.
    def write_stdlib_facts(target : String, facts : Workspace::CompilerFacts) : Nil
      key = stdlib_facts_key(target) || return
      w = Writer.new(PackKind::Facts, key)
      w.add(FileMeta.new("stdlib", 0_i64, 0_i64, 0_u64)) { |p| Cache.write_facts(p, facts) }
      w.write(pack_path(key))
      @facts_keys << key
    rescue ex
      Log.warn { "cache: cannot write #{key}: #{ex.message}" }
    end

    # True when *path* belongs to the global layer.
    def global?(path : String) : Bool
      !area_of(path).nil?
    end

    # The cached tree for *path* if the pack has it with this content.
    def lookup(path : String, size : Int64, hash : UInt64) : Items::ItemTree?
      area = area_of(path) || return nil
      pack = @packs[area.key]? || return miss
      rel = path[area.prefix.size..]
      meta = pack.meta?(rel) || return miss
      return miss unless meta.size == size && meta.hash == hash
      tree = pack.payload(rel).try(&.tree) || return miss
      @hit_count.add(1)
      tree
    rescue FormatError
      miss
    end

    # The cached tree for *path* when its size and mtime match the entry's
    # (no read needed). A miss here is not counted: the caller falls back
    # to `#lookup` by content.
    def lookup_unchanged(path : String, size : Int64, mtime : Int64) : Items::ItemTree?
      area = area_of(path) || return nil
      pack = @packs[area.key]? || return nil
      rel = path[area.prefix.size..]
      meta = pack.meta?(rel) || return nil
      return nil unless meta.mtime == mtime && meta.size == size
      tree = pack.payload(rel).try(&.tree) || return nil
      @hit_count.add(1)
      @unchanged_count.add(1)
      tree
    rescue FormatError
      nil
    end

    private def miss : Nil
      @miss_count.add(1)
      nil
    end

    # Remembers a freshly lowered tree for the next `#flush`. A file the
    # pack already has with other content (patched in this project's
    # `lib/`) is not recorded: the shared entry stays as published.
    def record(path : String, meta : FileMeta, tree : Items::ItemTree) : Nil
      area = area_of(path) || return
      rel = path[area.prefix.size..]
      return if @packs[area.key]?.try(&.meta?(rel))
      (@added[area.key] ||= {} of String => {FileMeta, Items::ItemTree})[rel] = {meta.copy_with(path: rel), tree}
    end

    # Writes packs that gained entries (old entries + new, atomically),
    # touches the packs that were used, and evicts stale packs. Errors are
    # logged, never raised: the cache is an optimisation.
    def flush : Nil
      @hits, @misses = @hit_count.get, @miss_count.get
      @unchanged_hits = @unchanged_count.get
      @added.each do |key, entries|
        area = @areas.find { |a| a.key == key } || next
        w = Writer.new(area.kind, key)
        if old = @packs[key]?
          old.files.each_key do |rel|
            next if entries.has_key?(rel)
            tree = old.payload(rel).try(&.tree) || next
            w.add(old.meta?(rel).not_nil!) { |p| p.tree(tree) }
          end
        end
        entries.each_value { |(meta, tree)| w.add(meta) { |p| p.tree(tree) } }
        path = pack_path(key)
        w.write(path)
        @packs[key] = Pack.read(path)
      rescue ex
        Log.warn { "cache: cannot write #{key}: #{ex.message}" }
      end
      @added.clear
      flush_expansions
      now = Time.utc
      @packs.each { |key, pack| File.touch(pack_path(key), now) if pack rescue nil }
      evict(now)
    end

    # Looks up persisted depth-0 expansion variants when both *macro_path*
    # and *call_path* belong to the same stdlib or shard pack root. Returns
    # `{area_prefix, variants}` on hit, or `nil` on miss.
    def lookup_expansions(
      macro_path : String,
      macro_range : TextRange,
      macro_fingerprint : UInt64,
      call_path : String,
      call_range : TextRange,
      call_text_hash : UInt64,
      scope_full_name : String,
      owner_kind : UInt8,
    ) : {String, Array(PersistedExpansionEntry)}?
      macro_area = area_of(macro_path) || return nil
      call_area = area_of(call_path) || return nil
      return nil unless macro_area.key == call_area.key

      prefix = macro_area.prefix
      table = expansion_pack_for(macro_area.key)
      pkey = PersistedExpansionKey.new(
        macro_path: macro_path[prefix.size..],
        macro_range: macro_range,
        macro_fingerprint: macro_fingerprint,
        call_path: call_path[prefix.size..],
        call_range: call_range,
        call_text_hash: call_text_hash,
        scope_full_name: scope_full_name,
        owner_kind: owner_kind,
      )
      variants = table[pkey]? || return nil
      return nil if variants.empty?
      {prefix, variants}
    end

    # Records a freshly produced eligible depth-0 expansion for `#flush_expansions`.
    # All non-virtual paths (*macro_path*, *call_path*, *span_map_call_path*,
    # and every segment path) must lie inside the same stdlib or shard pack root.
    def record_expansion(
      macro_path : String,
      macro_range : TextRange,
      macro_fingerprint : UInt64,
      call_path : String,
      call_range : TextRange,
      call_text_hash : UInt64,
      scope_full_name : String,
      owner_kind : UInt8,
      text : String,
      span_map_call_path : String?,
      span_map_call_range : TextRange,
      span_map_segments : Array(PersistedSpanSegment),
      raw_fingerprint : UInt64,
      skipped_file : Bool,
      reads : Array(PersistedRead),
      raw_tree : Items::ItemTree?,
    ) : Bool
      macro_area = area_of(macro_path) || return false
      call_area = area_of(call_path) || return false
      return false unless macro_area.key == call_area.key
      prefix = macro_area.prefix

      rel_sm_call_path = if p = span_map_call_path
                           return false unless p.starts_with?(prefix)
                           p[prefix.size..]
                         end
      rel_segments = Array(PersistedSpanSegment).new(span_map_segments.size)
      span_map_segments.each do |seg|
        rel_p = if p = seg.path
                  return false unless p.starts_with?(prefix)
                  p[prefix.size..]
                end
        rel_segments << PersistedSpanSegment.new(
          seg.out_start, seg.out_end, rel_p, seg.src_start, seg.src_end, seg.kind, seg.from_yield
        )
      end

      pkey = PersistedExpansionKey.new(
        macro_path: macro_path[prefix.size..],
        macro_range: macro_range,
        macro_fingerprint: macro_fingerprint,
        call_path: call_path[prefix.size..],
        call_range: call_range,
        call_text_hash: call_text_hash,
        scope_full_name: scope_full_name,
        owner_kind: owner_kind,
      )
      pentry = PersistedExpansionEntry.new(
        text: text,
        span_map: PersistedSpanMap.new(rel_sm_call_path, span_map_call_range, rel_segments),
        raw_fingerprint: raw_fingerprint,
        skipped_file: skipped_file,
        reads: reads.uniq,
        raw_tree: raw_tree,
      )

      entry_size = persisted_entry_bytes(pentry)
      return false if entry_size > MAX_EXPANSION_BYTES.to_i64

      key = macro_area.key
      table = expansion_pack_for(key)
      if variants = table[pkey]?
        if idx = variants.index { |existing| existing.reads == pentry.reads }
          existing = variants[idx]
          if same_persisted_entry?(existing, pentry)
            return false
          end
          old_size = persisted_entry_bytes(existing)
          return false if @expansion_pack_bytes[key] - old_size + entry_size > MAX_EXPANSION_BYTES.to_i64
          variants[idx] = pentry
          @expansion_pack_bytes[key] += entry_size - old_size
          @expansions_dirty << key
          return true
        end
        if variants.size >= MAX_EXPANSION_VARIANTS
          removed = variants.shift
          @expansion_pack_bytes[key] -= persisted_entry_bytes(removed)
          @expansion_pack_counts[key] -= 1
        end
      end

      if @expansion_pack_counts[key] >= MAX_EXPANSION_ENTRIES ||
         @expansion_pack_bytes[key] + entry_size > MAX_EXPANSION_BYTES.to_i64
        return false
      end

      (table[pkey] ||= [] of PersistedExpansionEntry) << pentry
      @expansion_pack_counts[key] += 1
      @expansion_pack_bytes[key] += entry_size
      @expansions_dirty << key
      true
    end

    # Writes expansion packs that gained entries (atomically) and touches
    # expansion packs that were used. Errors are logged, never raised.
    def flush_expansions : Nil
      now = Time.utc
      @expansions_dirty.each do |key|
        entries = @expansion_packs[key]? || next
        next if entries.empty?
        path = expansions_pack_path(key)
        Pack.write_expansions(path, key, entries)
        @expansions_touched << key
      rescue ex
        Log.warn { "cache: cannot write #{key} expansions: #{ex.message}" }
      end
      @expansions_dirty.clear
      @expansions_touched.each do |key|
        path = expansions_pack_path(key)
        File.touch(path, now) if File.file?(path) rescue nil
      end
      @expansions_touched.clear
    end

    private def expansion_pack_for(key : String) : Hash(PersistedExpansionKey, Array(PersistedExpansionEntry))
      return @expansion_packs[key] if @expansion_packs_loaded.includes?(key)
      @expansion_packs_loaded << key
      path = expansions_pack_path(key)
      entries = if File.file?(path)
                  begin
                    loaded = Pack.read_expansions(path, expected_key: key)
                    @expansions_touched << key
                    loaded
                  rescue ex : FormatError
                    Log.warn { "cache: #{path}: #{ex.message}, ignored" }
                    {} of PersistedExpansionKey => Array(PersistedExpansionEntry)
                  end
                else
                  {} of PersistedExpansionKey => Array(PersistedExpansionEntry)
                end
      count = 0
      bytes = 0_i64
      entries.each_value do |variants|
        variants.each do |e|
          count += 1
          bytes += persisted_entry_bytes(e)
        end
      end
      @expansion_pack_counts[key] = count
      @expansion_pack_bytes[key] = bytes
      @expansion_packs[key] = entries
    end

    private def same_persisted_entry?(a : PersistedExpansionEntry, b : PersistedExpansionEntry) : Bool
      a.text == b.text &&
        a.span_map == b.span_map &&
        a.raw_fingerprint == b.raw_fingerprint &&
        a.skipped_file == b.skipped_file &&
        a.reads == b.reads &&
        a.raw_tree.nil? == b.raw_tree.nil?
    end

    private def persisted_entry_bytes(entry : PersistedExpansionEntry) : Int64
      bytes = entry.text.bytesize.to_i64
      bytes += entry.span_map.segments.size.to_i64 * 32
      bytes += entry.reads.size.to_i64 * 32
      if tree = entry.raw_tree
        bytes += tree.requires.size.to_i64 * 64 + tree.mixins.size.to_i64 * 64
        bytes += tree.macro_calls.size.to_i64 * 128 + tree.inline_macros.size.to_i64 * 96
        tree.each_item do |item|
          bytes += 256 + item.mixins.size.to_i64 * 64
          bytes += item.macro_calls.size.to_i64 * 128 + item.inline_macros.size.to_i64 * 96
        end
      end
      bytes
    end

    private def evict(now : Time) : Nil
      packs = File.join(@dir, "packs")
      return unless Dir.exists?(packs)
      Dir.each_child(packs) do |name|
        full = File.join(packs, name)
        info = File.info?(full) || next
        File.delete?(full) if now - info.modification_time > EVICT_AFTER
      end
    rescue ex : File::Error
      Log.warn { "cache: eviction failed: #{ex.message}" }
    end

    def pack_path(key : String) : String
      File.join(@dir, "packs", key.gsub(/[^A-Za-z0-9._+-]/, '_') + ".pack")
    end

    def expansions_pack_path(key : String) : String
      File.join(@dir, "packs", key.gsub(/[^A-Za-z0-9._+-]/, '_') + ".expansions.pack")
    end

    def memory_stats
      packs_count = 0
      packs_bytes = 0_i64
      @packs.each_value do |p|
        next unless p
        packs_count += 1
        packs_bytes += p.bytesize
      end
      exp_entries = 0
      @expansion_pack_counts.each_value { |n| exp_entries += n }
      exp_bytes = 0_i64
      @expansion_pack_bytes.each_value { |b| exp_bytes += b }
      {
        packs_count:             packs_count,
        packs_bytes:             packs_bytes,
        expansion_packs_count:   @expansion_packs.size,
        expansion_packs_entries: exp_entries,
        expansion_packs_bytes:   exp_bytes,
      }
    end

    private def read_pack(area : Area) : Pack?
      path = pack_path(area.key)
      return nil unless File.file?(path)
      pack = Pack.read(path)
      if pack.build_key != Cache.build_key || pack.key != area.key
        Log.info { "cache: #{area.key} written by #{pack.build_key}, ignored" }
        return nil
      end
      pack
    rescue ex : FormatError
      Log.warn { "cache: #{path}: #{ex.message}, ignored" }
      nil
    end

    private def area_of(path : String) : Area?
      @areas.find { |a| path.starts_with?(a.prefix) }
    end

    private def dir_prefix(dir : String) : String
      dir.ends_with?('/') ? dir : dir + "/"
    end
  end
end
