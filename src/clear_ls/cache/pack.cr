require "../items/item"
require "../items/cond"
require "../macros/span_map"
require "../base/stable_hash"
require "log"
require "../version"

module ClearLS::Cache
  Log = ::Log.for("clear-ls.cache")

  # Bumped when the pack layout or any payload encoding changes (bump the
  # patch version too: an old pack must never be read by a new binary).
  SCHEMA = 9_u32

  MAGIC = "CLSC".to_slice

  # Read failure: wrong magic/schema/build, checksum mismatch, truncation.
  # Callers treat the pack as missing.
  class FormatError < Exception
  end

  # What a pack was written by. A pack whose key differs from the running
  # binary's is ignored (and rewritten).
  def self.build_key : String
    "#{VERSION}+#{BUILD_ID}"
  end

  # Set at compile time: the git commit of the source plus a digest of
  # uncommitted changes to `src/` (empty for a clean tree), and the
  # grammar commit. A work-in-progress build never reads packs of another.
  BUILD_ID = {{ `sh #{__DIR__}/../../../tools/build/build_id.sh`.chomp.stringify }}

  enum PackKind : UInt8
    Stdlib
    Shard
    Local
    Facts      # the stdlib's compiler facts (global layer)
    Expansions # depth-0 macro expansions for a stdlib or shard pack
  end

  # One file in a pack: how to validate it and its payload.
  record FileMeta, path : String, size : Int64, mtime : Int64, hash : UInt64

  enum PersistedReadKind : UInt8
    Flag    = 0
    Version = 1
  end

  # Process-independent reflection dependency persisted with an expansion.
  # Only `FlagRead` and `VersionRead` are allowed; entries with `PathRead` or
  # `TypeMetaRead` are never persisted.
  record PersistedRead,
    kind : PersistedReadKind,
    text : String? = nil,
    flag_value : Bool = false do
    def self.flag(name : String, value : Bool) : self
      new(PersistedReadKind::Flag, name, value)
    end

    def self.version(version : String?) : self
      new(PersistedReadKind::Version, version, false)
    end
  end

  # Path-based mirror of `Macros::SpanSegment`. `path == nil` represents
  # `VIRTUAL_FILE_ID` (`UInt32::MAX`); otherwise `path` is relative to the
  # pack root.
  record PersistedSpanSegment,
    out_start : UInt32,
    out_end : UInt32,
    path : String?,
    src_start : UInt32,
    src_end : UInt32,
    kind : Macros::SpanKind,
    from_yield : Bool = false

  # Path-based mirror of `Macros::SpanMap`. `call_path == nil` represents
  # `VIRTUAL_FILE_ID`.
  record PersistedSpanMap,
    call_path : String?,
    call_range : TextRange,
    segments : Array(PersistedSpanSegment)

  # Process-independent expansion cache key (relative paths within the pack
  # root, no `FileId`s, `TypeId`s, or `ExpansionStore` IDs).
  record PersistedExpansionKey,
    macro_path : String,
    macro_range : TextRange,
    macro_fingerprint : UInt64,
    call_path : String,
    call_range : TextRange,
    call_text_hash : UInt64,
    scope_full_name : String,
    owner_kind : UInt8

  # One persisted depth-0 expansion variant.
  record PersistedExpansionEntry,
    text : String,
    span_map : PersistedSpanMap,
    raw_fingerprint : UInt64,
    skipped_file : Bool,
    reads : Array(PersistedRead),
    raw_tree : Items::ItemTree? = nil

  # Encodes item trees (and the local layer's extras) with a string
  # table: every string is written once and referenced by index.
  #
  # Layout (all integers little-endian):
  #
  #   magic "CLSC" | schema u32 | build key | kind u8 | pack key
  #   strings: count u32, then each as length u32 + bytes
  #   directory: count u32, then per file: path str, size i64, mtime i64,
  #              hash u64, payload offset u32, payload length u32
  #   payloads (offsets relative to the start of this section)
  #   checksum u64: StableHash of everything before it
  #
  # `str` in the header is length u32 + bytes; elsewhere strings are
  # table indices (u32, 0 = nil, n = table entry n - 1).
  class Writer
    @strings = [] of String
    @string_ids = {} of String => UInt32
    @payloads = IO::Memory.new
    @files = [] of {FileMeta, UInt32, UInt32}

    def initialize(@kind : PackKind, @key : String)
    end

    # Adds one file; the block writes its payload (`#tree`, `#str`, ...).
    def add(meta : FileMeta, & : Payload ->) : Nil
      start = @payloads.pos.to_u32
      yield Payload.new(@payloads, self)
      @files << {meta, start, @payloads.pos.to_u32 - start}
    end

    # Index of *s* in the string table (1-based; 0 is nil).
    def intern(s : String?) : UInt32
      return 0_u32 unless s
      @string_ids[s] ||= begin
        @strings << s
        @strings.size.to_u32
      end
    end

    def to_slice : Bytes
      io = IO::Memory.new
      io.write(MAGIC)
      u32(io, SCHEMA)
      raw(io, Cache.build_key)
      io.write_byte(@kind.value)
      raw(io, @key)
      u32(io, @strings.size.to_u32)
      @strings.each { |s| raw(io, s) }
      u32(io, @files.size.to_u32)
      @files.each do |(m, off, len)|
        raw(io, m.path)
        io.write_bytes(m.size, IO::ByteFormat::LittleEndian)
        io.write_bytes(m.mtime, IO::ByteFormat::LittleEndian)
        io.write_bytes(m.hash, IO::ByteFormat::LittleEndian)
        u32(io, off)
        u32(io, len)
      end
      io.write(@payloads.to_slice)
      io.write_bytes(StableHash.hash(io.to_slice), IO::ByteFormat::LittleEndian)
      io.to_slice
    end

    # Writes the pack atomically: a temp file renamed over *path*, so a
    # concurrent reader sees the old pack or the new one, never a part.
    def write(path : String) : Nil
      Dir.mkdir_p(File.dirname(path))
      tmp = "#{path}.tmp.#{Process.pid}.#{Random.rand(UInt32::MAX)}"
      File.write(tmp, to_slice)
      File.rename(tmp, path)
    rescue ex
      File.delete?(tmp) if tmp
      raise ex
    end

    private def u32(io : IO, v : UInt32) : Nil
      io.write_bytes(v, IO::ByteFormat::LittleEndian)
    end

    private def raw(io : IO, s : String) : Nil
      u32(io, s.bytesize.to_u32)
      io << s
    end
  end

  # Writes one payload. Strings go through the pack's string table.
  struct Payload
    def initialize(@io : IO::Memory, @writer : Writer)
    end

    def u8(v : UInt8) : Nil
      @io.write_byte(v)
    end

    def u32(v : UInt32) : Nil
      @io.write_bytes(v, IO::ByteFormat::LittleEndian)
    end

    def u64(v : UInt64) : Nil
      @io.write_bytes(v, IO::ByteFormat::LittleEndian)
    end

    def bool(v : Bool) : Nil
      u8(v ? 1_u8 : 0_u8)
    end

    def str(s : String?) : Nil
      u32(@writer.intern(s))
    end

    def strs(a : Array(String)) : Nil
      u32(a.size.to_u32)
      a.each { |s| str(s) }
    end

    def opt_i32(v : Int32?) : Nil
      u32(v ? (v + 1).to_u32 : 0_u32)
    end

    def range(r : TextRange) : Nil
      u32(r.start)
      u32(r.end)
    end

    def opt_range(r : TextRange?) : Nil
      if r
        u8(1)
        range(r)
      else
        u8(0)
      end
    end

    def u32s(a : Array(UInt32)) : Nil
      u32(a.size.to_u32)
      a.each { |v| u32(v) }
    end

    def cond(c : Items::Cond) : Nil
      case c
      when Items::Cond::Flag
        u8(0); str(c.name)
      when Items::Cond::Not
        u8(1); cond(c.inner)
      when Items::Cond::And
        u8(2); cond(c.left); cond(c.right)
      when Items::Cond::Or
        u8(3); cond(c.left); cond(c.right)
      when Items::Cond::Unknown
        u8(4); str(c.text)
      else
        raise "unknown Cond #{c.class}"
      end
    end

    def conds(a : Array(Items::Cond)) : Nil
      u32(a.size.to_u32)
      a.each { |c| cond(c) }
    end

    def macro_call(mc : Items::MacroCall) : Nil
      str(mc.receiver)
      str(mc.name)
      range(mc.range)
      range(mc.name_range)
      opt_range(mc.block_range)
      bool(mc.has_block)
      u32(mc.pos_count.to_u32)
      strs(mc.named_keys)
      bool(mc.has_splat)
      bool(mc.has_double_splat)
      u8(mc.visibility.value.to_u8)
      str(mc.doc)
      strs(mc.annotations)
      conds(mc.conditions)
      u64(mc.text_hash)
      u32(mc.order)
      bool(mc.builtin)
    end

    def inline_macro(im : Items::InlineMacro) : Nil
      u8(im.kind.value)
      range(im.range)
      u8(im.visibility.value.to_u8)
      str(im.doc)
      strs(im.annotations)
      conds(im.conditions)
      u64(im.text_hash)
      u32(im.order)
    end

    def tree(t : Items::ItemTree) : Nil
      u32(t.items.size.to_u32)
      t.items.each { |i| item(i) }
      u32(t.requires.size.to_u32)
      t.requires.each { |r| str(r.path); range(r.range); conds(r.conditions); u32(r.order) }
      bool(t.recovered)
      u32(t.mixins.size.to_u32)
      t.mixins.each { |m| str(m.path); bool(m.extend); range(m.range); conds(m.conditions); u32(m.order) }
      u32(t.macro_calls.size.to_u32)
      t.macro_calls.each { |mc| macro_call(mc) }
      u32(t.inline_macros.size.to_u32)
      t.inline_macros.each { |im| inline_macro(im) }
    end

    def item(i : Items::Item) : Nil
      u8(i.kind.value.to_u8)
      str(i.name)
      range(i.range)
      range(i.name_range)
      u8(i.visibility.value.to_u8)
      u8(i.origin.value.to_u8)
      str(i.doc)
      strs(i.annotations)
      conds(i.conditions)
      if h = i.header
        u8(1)
        strs(h.path); bool(h.global); strs(h.type_params); opt_i32(h.splat_index)
        str(h.superclass); bool(h.is_abstract); str(h.base_type)
      else
        u8(0)
      end
      if s = i.signature
        u8(1)
        u32(s.params.size.to_u32)
        s.params.each do |p|
          u8(p.kind.value.to_u8); str(p.name); str(p.external_name)
          str(p.restriction); str(p.default); range(p.range)
        end
        str(s.return_type); strs(s.free_vars); str(s.receiver)
        bool(s.is_abstract); bool(s.variadic); str(s.real_name)
      else
        u8(0)
      end
      str(i.detail)
      bool(i.initializer?)
      u32(i.order)
      u64(i.body_hash)
      u32(i.mixins.size.to_u32)
      i.mixins.each do |m|
        str(m.path)
        bool(m.extend)
        range(m.range)
        conds(m.conditions)
        u32(m.order)
      end
      u32(i.macro_calls.size.to_u32)
      i.macro_calls.each { |mc| macro_call(mc) }
      u32(i.inline_macros.size.to_u32)
      i.inline_macros.each { |im| inline_macro(im) }
      u32(i.children.size.to_u32)
      i.children.each { |c| item(c) }
    end

    def expansions(entries : Hash(PersistedExpansionKey, Array(PersistedExpansionEntry))) : Nil
      u32(entries.size.to_u32)
      entries.each do |key, variants|
        expansion_key(key)
        u32(variants.size.to_u32)
        variants.each { |entry| expansion_entry(entry) }
      end
    end

    private def expansion_key(key : PersistedExpansionKey) : Nil
      str(key.macro_path)
      range(key.macro_range)
      u64(key.macro_fingerprint)
      str(key.call_path)
      range(key.call_range)
      u64(key.call_text_hash)
      str(key.scope_full_name)
      u8(key.owner_kind)
    end

    private def expansion_entry(entry : PersistedExpansionEntry) : Nil
      str(entry.text)
      span_map(entry.span_map)
      u64(entry.raw_fingerprint)
      bool(entry.skipped_file)
      u32(entry.reads.size.to_u32)
      entry.reads.each { |r| persisted_read(r) }
      if t = entry.raw_tree
        bool(true)
        tree(t)
      else
        bool(false)
      end
    end

    private def span_map(sm : PersistedSpanMap) : Nil
      str(sm.call_path)
      range(sm.call_range)
      u32(sm.segments.size.to_u32)
      sm.segments.each do |seg|
        u32(seg.out_start)
        u32(seg.out_end)
        str(seg.path)
        u32(seg.src_start)
        u32(seg.src_end)
        u8(seg.kind.value)
        bool(seg.from_yield)
      end
    end

    private def persisted_read(r : PersistedRead) : Nil
      u8(r.kind.value)
      case r.kind
      in .flag?
        str(r.text)
        bool(r.flag_value)
      in .version?
        str(r.text)
      end
    end
  end

  # A pack read into memory. Payloads are decoded on demand (`#tree`).
  class Pack
    getter kind : PackKind
    getter key : String
    getter build_key : String
    # Path → metadata and payload bounds.
    getter files = {} of String => {FileMeta, UInt32, UInt32}
    @strings = [] of String
    @payload_base = 0
    @bytes : Bytes

    def bytesize : Int64
      @bytes.bytesize.to_i64
    end

    def self.read(path : String) : Pack
      new(File.open(path, &.getb_to_end))
    rescue ex : File::Error | IO::Error
      raise FormatError.new("cannot read #{path}: #{ex.message}")
    end

    def self.write_expansions(
      path : String,
      key : String,
      entries : Hash(PersistedExpansionKey, Array(PersistedExpansionEntry)),
    ) : Nil
      w = Writer.new(PackKind::Expansions, key)
      w.add(FileMeta.new("expansions", 0_i64, 0_i64, 0_u64)) { |p| p.expansions(entries) }
      w.write(path)
    end

    def self.read_expansions(
      path : String,
      expected_key : String? = nil,
    ) : Hash(PersistedExpansionKey, Array(PersistedExpansionEntry))
      decode_expansions(read(path), expected_key)
    end

    def self.read_expansions_bytes(
      bytes : Bytes,
      expected_key : String? = nil,
    ) : Hash(PersistedExpansionKey, Array(PersistedExpansionEntry))
      decode_expansions(new(bytes), expected_key)
    end

    private def self.decode_expansions(
      pack : Pack,
      expected_key : String?,
    ) : Hash(PersistedExpansionKey, Array(PersistedExpansionEntry))
      unless pack.build_key == Cache.build_key
        raise FormatError.new("build key #{pack.build_key}, expected #{Cache.build_key}")
      end
      unless pack.kind.expansions?
        raise FormatError.new("pack kind #{pack.kind}, expected Expansions")
      end
      if expected_key && pack.key != expected_key
        raise FormatError.new("pack key #{pack.key}, expected #{expected_key}")
      end
      reader = pack.payload("expansions") || raise FormatError.new("missing expansions payload")
      begin
        reader.expansions
      rescue ex : IO::EOFError | ArgumentError | IndexError | OverflowError
        raise FormatError.new("truncated or corrupt expansions: #{ex.message}")
      end
    end

    def initialize(@bytes : Bytes)
      @build_key = @key = ""
      @kind = PackKind::Local
      begin
        parse
      rescue ex : IO::EOFError | ArgumentError | IndexError | OverflowError
        raise FormatError.new("truncated or corrupt: #{ex.message}")
      end
    end

    private def parse : Nil
      raise FormatError.new("too short") if @bytes.size < MAGIC.size + 12
      body = @bytes[0, @bytes.size - 8]
      sum = IO::ByteFormat::LittleEndian.decode(UInt64, @bytes[@bytes.size - 8, 8])
      raise FormatError.new("checksum mismatch") unless StableHash.hash(body) == sum
      io = IO::Memory.new(body, writable: false)
      magic = Bytes.new(4)
      io.read_fully(magic)
      raise FormatError.new("bad magic") unless magic == MAGIC
      schema = u32(io)
      raise FormatError.new("schema #{schema}, expected #{SCHEMA}") unless schema == SCHEMA
      @build_key = raw(io)
      @kind = PackKind.new(io.read_byte || raise FormatError.new("truncated"))
      @key = raw(io)
      u32(io).times { @strings << raw(io) }
      u32(io).times do
        path = raw(io)
        size = io.read_bytes(Int64, IO::ByteFormat::LittleEndian)
        mtime = io.read_bytes(Int64, IO::ByteFormat::LittleEndian)
        hash = io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
        @files[path] = {FileMeta.new(path, size, mtime, hash), u32(io), u32(io)}
      end
      @payload_base = io.pos
    end

    def meta?(path : String) : FileMeta?
      @files[path]?.try(&.[0])
    end

    # A reader positioned at *path*'s payload.
    def payload(path : String) : Reader?
      _, off, len = @files[path]? || return nil
      Reader.new(@bytes[@payload_base + off, len], @strings)
    end

    private def u32(io : IO) : UInt32
      io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
    end

    private def raw(io : IO) : String
      io.read_string(u32(io))
    end
  end

  # Decodes one payload (the mirror of `Payload`).
  class Reader
    def initialize(bytes : Bytes, @strings : Array(String))
      @io = IO::Memory.new(bytes, writable: false)
    end

    def u8 : UInt8
      @io.read_byte || raise FormatError.new("truncated payload")
    end

    def u32 : UInt32
      @io.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
    end

    def u64 : UInt64
      @io.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
    end

    def bool : Bool
      u8 != 0
    end

    def str : String?
      i = u32
      return nil if i == 0
      @strings[i - 1]? || raise FormatError.new("bad string index #{i}")
    end

    def str! : String
      str || raise FormatError.new("unexpected nil string")
    end

    def strs : Array(String)
      Array(String).new(u32) { str! }
    end

    def opt_i32 : Int32?
      v = u32
      v == 0 ? nil : (v - 1).to_i32
    end

    def range : TextRange
      TextRange.new(u32, u32)
    end

    def opt_range : TextRange?
      bool ? range : nil
    end

    def u32s : Array(UInt32)
      Array(UInt32).new(u32) { u32 }
    end

    def cond : Items::Cond
      case tag = u8
      when 0 then Items::Cond::Flag.new(str!)
      when 1 then Items::Cond::Not.new(cond)
      when 2 then Items::Cond::And.new(cond, cond)
      when 3 then Items::Cond::Or.new(cond, cond)
      when 4 then Items::Cond::Unknown.new(str!)
      else        raise FormatError.new("bad cond tag #{tag}")
      end
    end

    def conds : Array(Items::Cond)
      Array(Items::Cond).new(u32) { cond }
    end

    def macro_call : Items::MacroCall
      Items::MacroCall.new(
        receiver: str,
        name: str!,
        range: range,
        name_range: range,
        block_range: opt_range,
        has_block: bool,
        pos_count: u32.to_i32,
        named_keys: strs,
        has_splat: bool,
        has_double_splat: bool,
        visibility: Items::Visibility.from_value(u8),
        doc: str,
        annotations: strs,
        conditions: conds,
        text_hash: u64,
        order: u32,
        builtin: bool
      )
    end

    def inline_macro : Items::InlineMacro
      Items::InlineMacro.new(
        kind: Items::InlineKind.from_value(u8),
        range: range,
        visibility: Items::Visibility.from_value(u8),
        doc: str,
        annotations: strs,
        conditions: conds,
        text_hash: u64,
        order: u32,
      )
    end

    def tree : Items::ItemTree
      items = Array(Items::Item).new(u32) { item }
      requires = Array(Items::Require).new(u32) { Items::Require.new(str!, range, conds, u32) }
      recovered = bool
      mixins = Array(Items::TopLevelMixin).new(u32) { Items::TopLevelMixin.new(str!, bool, range, conds, u32) }
      macro_calls = Array(Items::MacroCall).new(u32) { macro_call }
      inline_macros = Array(Items::InlineMacro).new(u32) { inline_macro }
      Items::ItemTree.new(items, requires, recovered, mixins, macro_calls, inline_macros)
    end

    def item : Items::Item
      kind = Items::ItemKind.from_value(u8)
      name = str!
      range = self.range
      name_range = self.range
      visibility = Items::Visibility.from_value(u8)
      origin = Items::Origin.from_value(u8)
      doc = str
      annotations = strs
      conditions = conds
      header = if bool
                 Items::TypeHeader.new(strs, bool, strs, opt_i32, str, bool, str)
               end
      signature = if bool
                    params = Array(Items::Param).new(u32) do
                      Items::Param.new(Items::ParamKind.from_value(u8), str, str, str, str, self.range)
                    end
                    Items::Signature.new(params, str, strs, str, bool, bool, str)
                  end
      detail = str
      initializer = bool
      order = u32
      body_hash = u64
      item = Items::Item.new(kind, name, range, name_range, visibility: visibility, origin: origin,
        doc: doc, annotations: annotations, conditions: conditions, header: header,
        signature: signature, detail: detail, initializer: initializer, order: order,
        body_hash: body_hash)
      u32.times do
        item.mixins << Items::Mixin.new(str!, bool, self.range, conds, u32)
      end
      u32.times { item.macro_calls << macro_call }
      u32.times { item.inline_macros << inline_macro }
      u32.times { item.children << self.item }
      item
    end

    def expansions : Hash(PersistedExpansionKey, Array(PersistedExpansionEntry))
      count = u32
      result = Hash(PersistedExpansionKey, Array(PersistedExpansionEntry)).new(initial_capacity: count.to_i)
      count.times do
        key = expansion_key
        variants = Array(PersistedExpansionEntry).new(u32) { expansion_entry }
        result[key] = variants
      end
      result
    end

    private def expansion_key : PersistedExpansionKey
      PersistedExpansionKey.new(
        macro_path: str!,
        macro_range: range,
        macro_fingerprint: u64,
        call_path: str!,
        call_range: range,
        call_text_hash: u64,
        scope_full_name: str!,
        owner_kind: u8,
      )
    end

    private def expansion_entry : PersistedExpansionEntry
      text = str!
      sm = span_map
      raw_fingerprint = u64
      skipped_file = bool
      reads = Array(PersistedRead).new(u32) { persisted_read }
      raw_tree = bool ? tree : nil
      PersistedExpansionEntry.new(text, sm, raw_fingerprint, skipped_file, reads, raw_tree)
    end

    private def span_map : PersistedSpanMap
      call_path = str
      call_range = range
      segments = Array(PersistedSpanSegment).new(u32) do
        PersistedSpanSegment.new(
          out_start: u32,
          out_end: u32,
          path: str,
          src_start: u32,
          src_end: u32,
          kind: Macros::SpanKind.from_value(u8),
          from_yield: bool,
        )
      end
      PersistedSpanMap.new(call_path, call_range, segments)
    end

    private def persisted_read : PersistedRead
      case tag = u8
      when PersistedReadKind::Flag.value
        PersistedRead.flag(str!, bool)
      when PersistedReadKind::Version.value
        PersistedRead.version(str)
      else
        raise FormatError.new("bad persisted read kind #{tag}")
      end
    end
  end
end
