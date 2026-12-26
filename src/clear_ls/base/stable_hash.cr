module ClearLS
  # XXH64 with seed 0: a hash that is the same in every process, unlike
  # `Object#hash` (seeded randomly at start-up). Use it for anything that
  # is persisted or compared across processes: item fingerprints, word
  # sets, content digests in the cache.
  module StableHash
    P1 = 0x9E3779B185EBCA87_u64
    P2 = 0xC2B2AE3D27D4EB4F_u64
    P3 = 0x165667B19E3779F9_u64
    P4 = 0x85EBCA77C2B2AE63_u64
    P5 = 0x27D4EB2F165667C5_u64

    def self.hash(s : String) : UInt64
      hash(s.to_slice)
    end

    # Streams bytes through an incremental XXH64 (seed 0) `IO` without
    # allocating an intermediate `String` buffer.
    def self.build(& : IO ->) : UInt64
      hasher = Hasher.new
      yield hasher
      hasher.finish
    end

    class Hasher < IO
      def initialize
        @total_len = 0_u64
        @v1 = 0_u64 &+ P1 &+ P2
        @v2 = P2
        @v3 = 0_u64
        @v4 = 0_u64 &- P1
        @buf = StaticArray(UInt8, 32).new(0_u8)
        @buf_len = 0
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("StableHash::Hasher is write-only")
      end

      def write_byte(byte : UInt8) : Nil
        @total_len &+= 1_u64
        @buf[@buf_len] = byte
        @buf_len += 1
        if @buf_len == 32
          consume_stripe(@buf.to_unsafe)
          @buf_len = 0
        end
      end

      def write(slice : Bytes) : Nil
        len = slice.size
        return if len == 0
        @total_len &+= len.to_u64
        ptr = slice.to_unsafe
        i = 0

        if @buf_len > 0
          if @buf_len + len < 32
            (@buf.to_unsafe + @buf_len).copy_from(ptr, len)
            @buf_len += len
            return
          end
          fill = 32 - @buf_len
          (@buf.to_unsafe + @buf_len).copy_from(ptr, fill)
          consume_stripe(@buf.to_unsafe)
          @buf_len = 0
          i += fill
        end

        while i + 32 <= len
          consume_stripe(ptr + i)
          i += 32
        end

        if i < len
          rem = len - i
          @buf.to_unsafe.copy_from(ptr + i, rem)
          @buf_len = rem
        end
      end

      def finish : UInt64
        if @total_len >= 32
          h = StableHash.rotl(@v1, 1) &+ StableHash.rotl(@v2, 7) &+ StableHash.rotl(@v3, 12) &+ StableHash.rotl(@v4, 18)
          h = StableHash.merge(h, @v1)
          h = StableHash.merge(h, @v2)
          h = StableHash.merge(h, @v3)
          h = StableHash.merge(h, @v4)
        else
          h = P5
        end
        h &+= @total_len
        ptr = @buf.to_unsafe
        len = @buf_len
        i = 0
        while i + 8 <= len
          h ^= StableHash.round(0_u64, StableHash.read64(ptr + i))
          h = StableHash.rotl(h, 27) &* P1 &+ P4
          i += 8
        end
        if i + 4 <= len
          h ^= StableHash.read32(ptr + i).to_u64 &* P1
          h = StableHash.rotl(h, 23) &* P2 &+ P3
          i += 4
        end
        while i < len
          h ^= ptr[i].to_u64 &* P5
          h = StableHash.rotl(h, 11) &* P1
          i += 1
        end
        h ^= h >> 33
        h &*= P2
        h ^= h >> 29
        h &*= P3
        h ^ (h >> 32)
      end

      @[AlwaysInline]
      private def consume_stripe(p : UInt8*) : Nil
        @v1 = StableHash.round(@v1, StableHash.read64(p))
        @v2 = StableHash.round(@v2, StableHash.read64(p + 8))
        @v3 = StableHash.round(@v3, StableHash.read64(p + 16))
        @v4 = StableHash.round(@v4, StableHash.read64(p + 24))
      end
    end

    def self.hash(data : Bytes) : UInt64
      ptr = data.to_unsafe
      len = data.size
      i = 0
      if len >= 32
        v1 = 0_u64 &+ P1 &+ P2
        v2 = P2
        v3 = 0_u64
        v4 = 0_u64 &- P1
        while i + 32 <= len
          v1 = round(v1, read64(ptr + i))
          v2 = round(v2, read64(ptr + i + 8))
          v3 = round(v3, read64(ptr + i + 16))
          v4 = round(v4, read64(ptr + i + 24))
          i += 32
        end
        h = rotl(v1, 1) &+ rotl(v2, 7) &+ rotl(v3, 12) &+ rotl(v4, 18)
        h = merge(h, v1)
        h = merge(h, v2)
        h = merge(h, v3)
        h = merge(h, v4)
      else
        h = P5
      end
      h &+= len.to_u64
      while i + 8 <= len
        h ^= round(0_u64, read64(ptr + i))
        h = rotl(h, 27) &* P1 &+ P4
        i += 8
      end
      if i + 4 <= len
        h ^= read32(ptr + i).to_u64 &* P1
        h = rotl(h, 23) &* P2 &+ P3
        i += 4
      end
      while i < len
        h ^= ptr[i].to_u64 &* P5
        h = rotl(h, 11) &* P1
        i += 1
      end
      h ^= h >> 33
      h &*= P2
      h ^= h >> 29
      h &*= P3
      h ^ (h >> 32)
    end

    @[AlwaysInline]
    protected def self.round(acc : UInt64, input : UInt64) : UInt64
      rotl(acc &+ input &* P2, 31) &* P1
    end

    @[AlwaysInline]
    protected def self.merge(h : UInt64, v : UInt64) : UInt64
      (h ^ round(0_u64, v)) &* P1 &+ P4
    end

    @[AlwaysInline]
    protected def self.rotl(x : UInt64, r : Int32) : UInt64
      (x << r) | (x >> (64 - r))
    end

    # Little-endian loads (unaligned).
    @[AlwaysInline]
    protected def self.read64(p : UInt8*) : UInt64
      v = uninitialized UInt64
      p.copy_to(pointerof(v).as(UInt8*), 8)
      {% if IO::ByteFormat::SystemEndian == IO::ByteFormat::BigEndian %} v.byte_swap {% else %} v {% end %}
    end

    @[AlwaysInline]
    protected def self.read32(p : UInt8*) : UInt32
      v = uninitialized UInt32
      p.copy_to(pointerof(v).as(UInt8*), 4)
      {% if IO::ByteFormat::SystemEndian == IO::ByteFormat::BigEndian %} v.byte_swap {% else %} v {% end %}
    end
  end
end
