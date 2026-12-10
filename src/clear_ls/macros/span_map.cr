require "../base/text_range"

module ClearLS::Macros
  enum SpanKind : UInt8
    Exact    # 1-to-1 byte copy from caller source ({{ yield }}, {{ block.body }}, NodeV {{ arg }}, NodeV#id)
    CallSite # computed value or literal (loops, string interpolation, literals, etc.)
    MacroDef # literal text from the macro body
  end

  record SpanSegment,
    out_start : UInt32,
    out_end : UInt32,
    file : FileId,
    src_start : UInt32,
    src_end : UInt32,
    kind : SpanKind,
    from_yield : Bool = false

  class SpanRecorder
    getter segments = [] of SpanSegment

    def record(out_start : UInt32, out_end : UInt32, file : FileId, src_start : UInt32, src_end : UInt32, kind : SpanKind, from_yield : Bool = false) : Nil
      return if out_end <= out_start

      if !kind.exact? && !@segments.empty?
        last = @segments.last
        if !last.kind.exact? && last.kind == kind && last.file == file && last.out_end == out_start && last.from_yield == from_yield
          if last.src_start == src_start && last.src_end == src_end
            @segments[-1] = SpanSegment.new(last.out_start, out_end, file, last.src_start, last.src_end, kind, from_yield)
            return
          elsif kind.macro_def? && last.src_end == src_start
            @segments[-1] = SpanSegment.new(last.out_start, out_end, file, last.src_start, src_end, kind, from_yield)
            return
          end
        end
      end

      @segments << SpanSegment.new(out_start, out_end, file, src_start, src_end, kind, from_yield)
    end

    def finish(call_file : FileId, call_range : TextRange) : SpanMap
      SpanMap.new(call_file, call_range, @segments.dup)
    end
  end

  class SpanMap
    getter call_file : FileId
    getter call_range : TextRange
    getter segments : Array(SpanSegment)

    def initialize(@call_file : FileId, @call_range : TextRange, @segments : Array(SpanSegment) = [] of SpanSegment)
    end

    # Maps an output byte range back to `{source_file, source_range, SpanKind}`.
    # - If `out_range` falls completely within a single `Exact` segment
    #   (`seg.out_start <= out_range.start && out_range.end <= seg.out_end`):
    #   translate 1-to-1:
    #   `src_start = seg.src_start + (out_range.start - seg.out_start)`
    #   `src_end = seg.src_start + (out_range.end - seg.out_start)`
    #   return `{seg.file, TextRange.new(src_start, src_end), SpanKind::Exact}`.
    # - Otherwise fall back to `{@call_file, @call_range, SpanKind::CallSite}`.
    def to_source(out_range : TextRange) : {FileId, TextRange, SpanKind}
      return {@call_file, @call_range, SpanKind::CallSite} if out_range.end < out_range.start

      if out_range.empty?
        if idx = @segments.bsearch_index { |s| s.out_end >= out_range.start }
          seg = @segments[idx]
          if seg.kind.exact? && seg.out_start <= out_range.start && out_range.end <= seg.out_end
            src_pos = seg.src_start + (out_range.start - seg.out_start)
            return {seg.file, TextRange.new(src_pos, src_pos), SpanKind::Exact}
          end
          if seg.out_end == out_range.start && idx + 1 < @segments.size
            nxt = @segments[idx + 1]
            if nxt.kind.exact? && nxt.out_start <= out_range.start && out_range.end <= nxt.out_end
              src_pos = nxt.src_start + (out_range.start - nxt.out_start)
              return {nxt.file, TextRange.new(src_pos, src_pos), SpanKind::Exact}
            end
          end
        end
      elsif idx = @segments.bsearch_index { |s| s.out_end > out_range.start }
        seg = @segments[idx]
        if seg.kind.exact? && seg.out_start <= out_range.start && out_range.end <= seg.out_end
          src_start = seg.src_start + (out_range.start - seg.out_start)
          src_end = seg.src_start + (out_range.end - seg.out_start)
          return {seg.file, TextRange.new(src_start, src_end), SpanKind::Exact}
        end
      end

      {@call_file, @call_range, SpanKind::CallSite}
    end

    # All `Exact` segments from `{{ yield }}` / `{{ block.body }}` (`seg.kind.exact? && seg.from_yield`),
    # optionally filtered to those whose output range is covered by *enclosing_out_range*.
    def yield_exact_segments(within enclosing_out_range : TextRange? = nil) : Array(SpanSegment)
      @segments.select do |seg|
        next false unless seg.kind.exact? && seg.from_yield
        if enc = enclosing_out_range
          enc.covers?(TextRange.new(seg.out_start, seg.out_end))
        else
          true
        end
      end
    end

    # Composes a nested expansion's `child` SpanMap (whose caller text IS this
    # expansion's output text, with `child.call_file == virtual_caller_file`)
    # through `self`, so EVERY segment in the returned SpanMap points to a real `FileId`:
    # - `child.call_file`/`child.call_range` maps via `self.to_source(child.call_range)`.
    # - Each `child` segment:
    #   - If `seg.file != virtual_caller_file` (e.g. MacroDef from macro B's real file, or already real): keep as-is!
    #   - If `seg.kind.exact?` and `seg.file == virtual_caller_file`:
    #     intersect `[seg.src_start, seg.src_end)` with `self.segments`:
    #     - Portions overlapping `self`'s `Exact` segments stay `Exact` with translated real `file`/`src_start`/`src_end` (preserving `from_yield: seg.from_yield || parent_seg.from_yield`).
    #     - Portions overlapping non-Exact segments become `CallSite` pointing to mapped call site.
    #   - Otherwise (`seg.file == virtual_caller_file` and non-Exact): map via `self.to_source(TextRange.new(seg.src_start, seg.src_end))` as `CallSite`.
    def compose(child : SpanMap, virtual_caller_file : FileId) : SpanMap
      mapped_call_file, mapped_call_range = if child.call_file == virtual_caller_file
                                              f, r, _ = to_source(child.call_range)
                                              {f, r}
                                            else
                                              {child.call_file, child.call_range}
                                            end

      rec = SpanRecorder.new

      child.segments.each do |seg|
        if seg.file != virtual_caller_file
          rec.record(seg.out_start, seg.out_end, seg.file, seg.src_start, seg.src_end, seg.kind, from_yield: seg.from_yield)
        elsif seg.kind.exact?
          compose_exact_segment(seg, mapped_call_file, mapped_call_range, rec)
        else
          src_file, src_range, _ = to_source(TextRange.new(seg.src_start, seg.src_end))
          rec.record(seg.out_start, seg.out_end, src_file, src_range.start, src_range.end, SpanKind::CallSite, from_yield: false)
        end
      end

      rec.finish(mapped_call_file, mapped_call_range)
    end

    # Rewrites `MacroDef` segments tagged with *from* so their source
    # coordinates are *to_range* in *to_file*. A macro generated by another
    # macro is parsed from that expansion's text; those offsets are not
    # positions in *to_file* until this retag.
    def retag_macro_defs(from : FileId, to_file : FileId, to_range : TextRange) : SpanMap
      changed = false
      new_segments = @segments.map do |seg|
        if seg.kind.macro_def? && seg.file == from
          changed = true
          SpanSegment.new(seg.out_start, seg.out_end, to_file, to_range.start, to_range.end, seg.kind, seg.from_yield)
        else
          seg
        end
      end
      changed ? SpanMap.new(@call_file, @call_range, new_segments) : self
    end

    # Shifts caller segments (`Exact`, `CallSite`, and `call_range`) of
    # *file* by *caller_delta*, and `MacroDef` segments of *file* by
    # *macro_def_delta*. A call that moved below an unmoved macro def must
    # not slide the macro def's own offsets.
    def shift_by_kind(file : FileId, caller_delta : Int64, macro_def_delta : Int64, trigger : {TextRange, TextRange}? = nil) : SpanMap
      new_call_range = if @call_file == file
                         remap_trigger(@call_range, caller_delta, trigger)
                       else
                         @call_range
                       end
      new_segments = @segments.map do |seg|
        next seg unless seg.file == file
        delta = seg.kind.macro_def? ? macro_def_delta : caller_delta
        old = TextRange.new(seg.src_start, seg.src_end)
        r = remap_trigger(old, delta, seg.kind.call_site? ? trigger : nil)
        next seg if r == old
        SpanSegment.new(seg.out_start, seg.out_end, seg.file, r.start, r.end, seg.kind, seg.from_yield)
      end
      SpanMap.new(@call_file, new_call_range, new_segments)
    end

    private def remap_trigger(range : TextRange, delta : Int64, trigger : {TextRange, TextRange}?) : TextRange
      return trigger[1] if trigger && range == trigger[0]
      delta == 0 ? range : shift_range(range, delta, 0_u32)
    end

    # Shifts source offsets for segments belonging to *file* (for incremental
    # in-place edits inside a file when declarations didn't change).
    # Any offset >= *after* is shifted by *delta* (clamped safely to >= 0).
    def shift_source(file : FileId, delta : Int64, after : UInt32 = 0_u32) : SpanMap
      new_call_range = if @call_file == file
                         shift_range(@call_range, delta, after)
                       else
                         @call_range
                       end

      new_segments = @segments.map do |seg|
        if seg.file == file
          r = shift_range(TextRange.new(seg.src_start, seg.src_end), delta, after)
          SpanSegment.new(seg.out_start, seg.out_end, seg.file, r.start, r.end, seg.kind, seg.from_yield)
        else
          seg
        end
      end

      SpanMap.new(@call_file, new_call_range, new_segments)
    end

    private def compose_exact_segment(seg : SpanSegment, mapped_call_file : FileId, mapped_call_range : TextRange, rec : SpanRecorder) : Nil
      cur = seg.src_start
      if idx = @segments.bsearch_index { |p| p.out_end > seg.src_start }
        while idx < @segments.size
          pseg = @segments[idx]
          break if pseg.out_start >= seg.src_end

          if cur < pseg.out_start
            gap_end = Math.min(pseg.out_start, seg.src_end)
            out_s = seg.out_start + (cur - seg.src_start)
            out_e = seg.out_start + (gap_end - seg.src_start)
            rec.record(out_s, out_e, mapped_call_file, mapped_call_range.start, mapped_call_range.end, SpanKind::CallSite, from_yield: false)
            cur = gap_end
          end

          ov_start = Math.max(cur, pseg.out_start)
          ov_end = Math.min(seg.src_end, pseg.out_end)
          if ov_end > ov_start
            out_s = seg.out_start + (ov_start - seg.src_start)
            out_e = seg.out_start + (ov_end - seg.src_start)
            if pseg.kind.exact?
              real_s = pseg.src_start + (ov_start - pseg.out_start)
              real_e = pseg.src_start + (ov_end - pseg.out_start)
              rec.record(out_s, out_e, pseg.file, real_s, real_e, SpanKind::Exact, from_yield: seg.from_yield || pseg.from_yield)
            else
              rec.record(out_s, out_e, mapped_call_file, mapped_call_range.start, mapped_call_range.end, SpanKind::CallSite, from_yield: false)
            end
            cur = ov_end
          end

          idx += 1
        end
      end

      if cur < seg.src_end
        out_s = seg.out_start + (cur - seg.src_start)
        rec.record(out_s, seg.out_end, mapped_call_file, mapped_call_range.start, mapped_call_range.end, SpanKind::CallSite, from_yield: false)
      end
    end

    private def shift_offset(offset : UInt32, delta : Int64, after : UInt32) : UInt32
      return offset if offset < after
      shifted = offset.to_i64 + delta
      shifted < 0 ? 0_u32 : shifted.to_u32
    end

    private def shift_range(range : TextRange, delta : Int64, after : UInt32) : TextRange
      s = shift_offset(range.start, delta, after)
      e = Math.max(s, shift_offset(range.end, delta, after))
      TextRange.new(s, e)
    end
  end
end
