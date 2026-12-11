module ClearLS::Semantics
  # Totals for one `DefMapBuilder#build`: how much declaration-level macro
  # expansion the build did, and whether a budget stopped it early.
  #
  # `expansions` counts stored expansions (nested expansions count too).
  # `expansion_bytes` sums their expanded text size. `failed` counts calls,
  # inline macros, and hooks that produced no expansion (a `{% raise %}`,
  # an unsupported macro method, or invalid expanded syntax). `capped` and
  # `hooks_capped` are true when a build budget was reached, so later
  # declarations in that build were not expanded.
  struct BuildStats
    getter expansions : Int32
    getter expansion_bytes : Int64
    getter failed : Int32
    getter? capped : Bool
    getter? hooks_capped : Bool

    ZERO = BuildStats.new

    def initialize(@expansions : Int32 = 0, @expansion_bytes : Int64 = 0_i64,
                   @failed : Int32 = 0, @capped : Bool = false, @hooks_capped : Bool = false)
    end

    def +(other : BuildStats) : BuildStats
      BuildStats.new(
        @expansions + other.expansions,
        @expansion_bytes + other.expansion_bytes,
        @failed + other.failed,
        capped? || other.capped?,
        hooks_capped? || other.hooks_capped?,
      )
    end

    def to_s(io : IO) : Nil
      io << "expansions " << @expansions
      io << ", " << @expansion_bytes << " bytes"
      io << ", " << @failed << " failed"
      io << ", capped" if capped?
      io << ", hooks capped" if hooks_capped?
    end
  end
end
