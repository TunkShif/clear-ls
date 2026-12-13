module ClearLS::Semantics
  # Totals for one `DefMapBuilder#build`: how much declaration-level macro
  # expansion the build did, and whether a budget stopped it early.
  #
  # `expansions` counts stored expansions (nested expansions count too).
  # `expansion_bytes` sums their expanded text size. `failed` counts calls,
  # inline macros, and hooks that produced no expansion (a `{% raise %}`,
  # an unsupported macro method, or invalid expanded syntax). `capped`,
  # `hooks_capped`, `bytes_capped`, `timed_out`, and `root_capped` report
  # which build or per-root guard was reached.
  struct BuildStats
    getter expansions : Int32
    getter expansion_bytes : Int64
    getter failed : Int32
    getter? capped : Bool
    getter? hooks_capped : Bool
    getter? bytes_capped : Bool
    getter? timed_out : Bool
    getter? root_capped : Bool

    ZERO = BuildStats.new

    def initialize(
      @expansions : Int32 = 0,
      @expansion_bytes : Int64 = 0_i64,
      @failed : Int32 = 0,
      @capped : Bool = false,
      @hooks_capped : Bool = false,
      @bytes_capped : Bool = false,
      @timed_out : Bool = false,
      @root_capped : Bool = false,
    )
    end

    def any_capped? : Bool
      capped? || hooks_capped? || bytes_capped? || timed_out? || root_capped?
    end

    def +(other : BuildStats) : BuildStats
      BuildStats.new(
        @expansions + other.expansions,
        @expansion_bytes + other.expansion_bytes,
        @failed + other.failed,
        capped? || other.capped?,
        hooks_capped? || other.hooks_capped?,
        bytes_capped? || other.bytes_capped?,
        timed_out? || other.timed_out?,
        root_capped? || other.root_capped?,
      )
    end

    def to_s(io : IO) : Nil
      io << "expansions " << @expansions
      io << ", " << @expansion_bytes << " bytes"
      io << ", " << @failed << " failed"
      io << ", capped" if capped?
      io << ", hooks capped" if hooks_capped?
      io << ", bytes capped" if bytes_capped?
      io << ", timed out" if timed_out?
      io << ", root fan-out capped" if root_capped?
    end
  end
end
