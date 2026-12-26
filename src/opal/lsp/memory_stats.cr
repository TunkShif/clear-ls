require "../base/memory"
require "../syntax/tree"

module Opal::LSP
  # `opal/memoryStats` → read-only process memory and cache attribution.
  #
  # Optional params: `{"gc": true, "trim": true}` runs `GC.collect` and/or
  # `Opal::Memory.trim` and includes before/after stage snapshots.
  class Server
    private def memory_stats(params : JSON::Any)
      do_gc = params.as_h?.try(&.["gc"]?.try(&.as_bool?)) || false
      do_trim = params.as_h?.try(&.["trim"]?.try(&.as_bool?)) || false

      stages = if do_gc || do_trim
                 before = memory_stage_snapshot
                 after_gc = nil
                 if do_gc
                   GC.collect
                   after_gc = memory_stage_snapshot
                 end
                 after_trim = nil
                 if do_trim
                   Opal::Memory.trim
                   after_trim = memory_stage_snapshot
                 end
                 {
                   before:     before,
                   after_gc:   after_gc,
                   after_trim: after_trim,
                 }
               else
                 nil
               end

      typing_entries = @typings.values.map { |(_, t)| t.memory_stats }

      {
        os:             Opal::Memory.os_stats,
        gc:             Opal::Memory.gc_stats,
        libc:           Opal::Memory.libc_stats,
        trees_live:     Syntax::Tree.live_count,
        vfs:            @vfs.memory_stats,
        body_cache:     @body_cache.memory_stats,
        typing_sources: @typing_sources.memory_stats,
        indexes:        @indexes.map(&.memory_stats),
        typings:        {
          count:   typing_entries.size,
          entries: typing_entries,
        },
        warmup: {
          done:   @warmup_done,
          bodies: @warmup_bodies,
        },
        jobs_active: @jobs.size,
        stages:      stages,
      }
    end

    private def memory_stage_snapshot
      {
        os:         Opal::Memory.os_stats,
        gc:         Opal::Memory.gc_stats,
        libc:       Opal::Memory.libc_stats,
        trees_live: Syntax::Tree.live_count,
      }
    end
  end
end
