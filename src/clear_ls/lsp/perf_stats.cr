require "../types/infer"

module ClearLS::LSP
  # Lightweight per-method latency tracker and `clearLs/perfStats` handler.
  #
  # Always collects bounded duration samples (last `MAX_SAMPLES` per method).
  # Setting `CLEAR_LS_SLOW_MS=<ms>` also logs a warning whenever a request
  # exceeds that threshold.
  class Server
    private class MethodTiming
      MAX_SAMPLES = 512

      getter count = 0_i64
      getter total_ms = 0.0
      getter max_ms = 0.0
      @samples = Array(Float64).new
      @cursor = 0

      def record(ms : Float64) : Nil
        @count += 1
        @total_ms += ms
        @max_ms = ms if ms > @max_ms
        if @samples.size < MAX_SAMPLES
          @samples << ms
        else
          @samples[@cursor] = ms
          @cursor = (@cursor + 1) % MAX_SAMPLES
        end
      end

      def to_stats
        sorted = @samples.sort
        {
          count:    @count,
          total_ms: @total_ms.round(2),
          p50_ms:   percentile(sorted, 50.0).round(2),
          p95_ms:   percentile(sorted, 95.0).round(2),
          p99_ms:   percentile(sorted, 99.0).round(2),
          max_ms:   @max_ms.round(2),
        }
      end

      private def percentile(sorted : Array(Float64), p : Float64) : Float64
        return 0.0 if sorted.empty?
        idx = ((p / 100.0) * (sorted.size - 1)).round.to_i.clamp(0, sorted.size - 1)
        sorted[idx]
      end
    end

    @perf_timings = {} of String => MethodTiming
    @slow_threshold_ms : Float64? = ENV["CLEAR_LS_SLOW_MS"]?.try(&.to_f?)

    private def record_request_timing(method : String, elapsed : Time::Span) : Nil
      return if method == "clearLs/memoryStats" || method == "clearLs/perfStats"
      ms = elapsed.total_milliseconds
      (@perf_timings[method] ||= MethodTiming.new).record(ms)
      if (thresh = @slow_threshold_ms) && ms >= thresh
        Log.warn { "slow request #{method}: #{ms.round(1)}ms" }
      end
    end

    private def perf_stats(params : JSON::Any)
      reset = params.as_h?.try(&.["reset"]?.try(&.as_bool?)) || false
      methods = {} of String => NamedTuple(
        count: Int64,
        total_ms: Float64,
        p50_ms: Float64,
        p95_ms: Float64,
        p99_ms: Float64,
        max_ms: Float64,
      )
      @perf_timings.keys.sort!.each do |m|
        methods[m] = @perf_timings[m].to_stats
      end
      index_stats = @indexes.map do |idx|
        s = idx.def_map_stats
        {
          root:                 idx.project.root,
          rebuilds:             idx.rebuilds,
          expansions:           s.expansions,
          expansion_bytes:      s.expansion_bytes,
          failed_expansions:    s.failed,
          capped:               s.capped?,
          hooks_capped:         s.hooks_capped?,
          bytes_capped:         s.bytes_capped?,
          timed_out:            s.timed_out?,
          root_capped:          s.root_capped?,
          expansion_cache_hits: idx.expansion_cache.hits,
          expansion_cache_miss: idx.expansion_cache.misses,
          expansion_cache_disk: idx.expansion_cache.persistent_hits,
        }
      end
      result = {
        methods:                  methods,
        capturing_names_rebuilds: Types::Infer.capturing_names_rebuilds,
        indexes:                  index_stats,
      }
      @perf_timings.clear if reset
      result
    end
  end
end
