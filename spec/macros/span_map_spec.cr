require "./support"

include ClearLS

private def byte_range_of(haystack : String, needle : String) : TextRange
  idx = haystack.byte_index(needle) || raise "needle #{needle.inspect} not found in #{haystack.inspect}"
  TextRange.new(idx.to_u32, (idx + needle.bytesize).to_u32)
end

private def slice_range(text : String, range : TextRange) : String
  text.byte_slice(range.start, range.size)
end

private class ConstNodeHost < Macros::Host
  def initialize(@const_node : Syntax::Node)
  end

  def resolve_path(text : String) : Macros::TypeRef | Syntax::Node | Nil
    text == "CONST_TYPE" ? @const_node : nil
  end
end

describe "Macros::SpanMap" do
  it "maps NodeV arguments and {{yield}} 1-to-1 to caller source" do
    macro_src = <<-CR
      macro node(name, &block)
        class {{name}} < BaseNode
          {{yield}}
        end
      end
      CR
    call_src = <<-CR
      node MyNode do
        def foo
          bar
        end
      end
      CR

    call_file = FileId.new(1_u32)
    macro_file = FileId.new(2_u32)
    macro_def = MacroSpec.find_macro_def(macro_src, "node")
    call_node = MacroSpec.parse_root(call_src).named_child(0).not_nil!

    res = Macros::Expander.new.expand_with_spans(macro_def, call_node, "caller.cr", call_file, macro_file)
    res.ok?.should be_true
    text = res.text.not_nil!
    span_map = res.span_map.not_nil!

    span_map.call_file.should eq call_file
    span_map.call_range.should eq call_node.range

    # `MyNode` in expanded text maps 1-to-1 to `MyNode` in caller source.
    out_name = byte_range_of(text, "MyNode")
    src_file, src_range, kind = span_map.to_source(out_name)
    src_file.should eq call_file
    kind.should eq Macros::SpanKind::Exact
    src_range.should eq byte_range_of(call_src, "MyNode")
    slice_range(call_src, src_range).should eq "MyNode"

    # `def foo ... end` inside `{{yield}}` maps 1-to-1 to caller source.
    def_src = "def foo\n    bar\n  end"
    out_def = byte_range_of(text, def_src)
    src_file, src_range, kind = span_map.to_source(out_def)
    src_file.should eq call_file
    kind.should eq Macros::SpanKind::Exact
    src_range.should eq byte_range_of(call_src, def_src)
    slice_range(call_src, src_range).should eq def_src

    # Sub-ranges inside the yielded block (e.g. `foo`, `bar`) also translate 1-to-1.
    out_bar = byte_range_of(text, "bar")
    src_file, src_range, kind = span_map.to_source(out_bar)
    src_file.should eq call_file
    kind.should eq Macros::SpanKind::Exact
    src_range.should eq byte_range_of(call_src, "bar")

    # `yield_exact_segments` returns the block body segment with `from_yield == true`.
    yield_segs = span_map.yield_exact_segments
    yield_segs.size.should eq 1
    yseg = yield_segs.first
    yseg.kind.should eq Macros::SpanKind::Exact
    yseg.from_yield.should be_true
    yseg.file.should eq call_file
    slice_range(text, TextRange.new(yseg.out_start, yseg.out_end)).should eq "#{def_src}\n"
    slice_range(call_src, TextRange.new(yseg.src_start, yseg.src_end)).should eq "#{def_src}\n"

    # `yield_exact_segments(within: ...)` filters by enclosing output range.
    class_out = byte_range_of(text, "class MyNode < BaseNode")
    span_map.yield_exact_segments(within: class_out).should be_empty
    span_map.yield_exact_segments(within: TextRange.new(0_u32, text.bytesize.to_u32)).size.should eq 1

    # A range spanning MacroDef + Exact + MacroDef falls back to CallSite.
    whole_class = TextRange.new(text.byte_index("class").not_nil!.to_u32, text.bytesize.to_u32)
    src_file, src_range, kind = span_map.to_source(whole_class)
    src_file.should eq call_file
    src_range.should eq call_node.range
    kind.should eq Macros::SpanKind::CallSite

    # MacroDef segments record macro_file.
    span_map.segments.any? { |s| s.kind.macro_def? && s.file == macro_file }.should be_true
  end

  it "maps {{name.id}} and {{block.body}} as Exact segments" do
    macro_src = <<-CR
      macro node(name, &block)
        class {{name.id}} < BaseNode
          {{block.body}}
        end
      end
      CR
    call_src = <<-CR
      node MyNode do
        def baz
          123
        end
      end
      CR

    call_file = FileId.new(3_u32)
    macro_file = FileId.new(4_u32)
    macro_def = MacroSpec.find_macro_def(macro_src, "node")
    call_node = MacroSpec.parse_root(call_src).named_child(0).not_nil!

    res = Macros::Expander.new.expand_with_spans(macro_def, call_node, "caller.cr", call_file, macro_file)
    res.ok?.should be_true
    text = res.text.not_nil!
    span_map = res.span_map.not_nil!

    out_name = byte_range_of(text, "MyNode")
    src_file, src_range, kind = span_map.to_source(out_name)
    src_file.should eq call_file
    kind.should eq Macros::SpanKind::Exact
    src_range.should eq byte_range_of(call_src, "MyNode")

    def_src = "def baz\n    123\n  end"
    out_def = byte_range_of(text, def_src)
    src_file, src_range, kind = span_map.to_source(out_def)
    src_file.should eq call_file
    kind.should eq Macros::SpanKind::Exact
    src_range.should eq byte_range_of(call_src, def_src)

    yield_segs = span_map.yield_exact_segments
    yield_segs.size.should eq 1
    yield_segs.first.from_yield.should be_true
    slice_range(call_src, TextRange.new(yield_segs.first.src_start, yield_segs.first.src_end)).should eq "#{def_src}\n"
  end

  it "maps computed values and non-caller nodes to CallSite" do
    # Computed string expression
    macro_src = <<-CR
      macro make(name)
        def {{"gen_" + name.stringify}}; end
      end
      CR
    call_src = "make(MyNode)"
    call_file = FileId.new(5_u32)
    macro_file = FileId.new(6_u32)

    macro_def = MacroSpec.find_macro_def(macro_src, "make")
    call_node = MacroSpec.parse_root(call_src).named_child(0).not_nil!
    res = Macros::Expander.new.expand_with_spans(macro_def, call_node, "caller.cr", call_file, macro_file)
    res.ok?.should be_true
    text = res.text.not_nil!
    span_map = res.span_map.not_nil!

    out_gen = byte_range_of(text, %("gen_MyNode"))
    src_file, src_range, kind = span_map.to_source(out_gen)
    src_file.should eq call_file
    src_range.should eq call_node.range
    kind.should eq Macros::SpanKind::CallSite

    # Same-file default parameter and constant resolution must NOT be treated as Exact caller spans.
    same_file_src = <<-CR
      CONST_TYPE = SomeConst
      macro m(a = DefaultArg)
        {{a}} + {{CONST_TYPE}}
      end
      m()
      CR
    root = MacroSpec.parse_root(same_file_src)
    const_node = root.named_children.find(&.kind.const_assign?).not_nil!.named_child(1).not_nil!
    same_macro = root.named_children.find(&.kind.macro_def?).not_nil!
    same_call = root.named_children.last

    res2 = Macros::Expander.new(ConstNodeHost.new(const_node))
      .expand_with_spans(same_macro, same_call, "same.cr", call_file, call_file)
    res2.ok?.should be_true
    text2 = res2.text.not_nil!
    span_map2 = res2.span_map.not_nil!

    span_map2.segments.any?(&.kind.exact?).should be_false
    _, r1, k1 = span_map2.to_source(byte_range_of(text2, "DefaultArg"))
    k1.should eq Macros::SpanKind::CallSite
    r1.should eq same_call.range
    _, r2, k2 = span_map2.to_source(byte_range_of(text2, "SomeConst"))
    k2.should eq Macros::SpanKind::CallSite
    r2.should eq same_call.range
  end

  it "resizes only CallSite segments that span the whole trigger" do
    file = FileId.new(5_u32)
    original = TextRange.new(10_u32, 20_u32)
    resized = TextRange.new(10_u32, 24_u32)
    recorder = Macros::SpanRecorder.new
    recorder.record(0_u32, 1_u32, file, original.start, original.end, Macros::SpanKind::CallSite)
    recorder.record(1_u32, 2_u32, file, 11_u32, 12_u32, Macros::SpanKind::CallSite)
    recorder.record(2_u32, 3_u32, file, original.start, original.end, Macros::SpanKind::MacroDef)
    shifted = recorder.finish(file, original).shift_by_kind(file, 0_i64, 0_i64, {original, resized})
    shifted.call_range.should eq resized
    shifted.segments.map { |s| TextRange.new(s.src_start, s.src_end) }
      .should eq [resized, TextRange.new(11_u32, 12_u32), original]
  end

  it "composes 2-level nested macro expansions back to the real FileId" do
    outer_src = <<-CR
      macro outer(name, &block)
        inner {{name}} do
          {{yield}}
        end
      end
      CR
    inner_src = <<-CR
      macro inner(cls, &block)
        class {{cls}} < BaseNode
          {{yield}}
        end
      end
      CR
    caller_src = <<-CR
      outer MyNode do
        def foo
          bar
        end
      end
      CR

    real_file = FileId.new(10_u32)
    outer_file = FileId.new(11_u32)
    inner_file = FileId.new(12_u32)
    virtual_file = FileId.new(9999_u32)

    outer_def = MacroSpec.find_macro_def(outer_src, "outer")
    inner_def = MacroSpec.find_macro_def(inner_src, "inner")
    outer_call = MacroSpec.parse_root(caller_src).named_child(0).not_nil!

    expander = Macros::Expander.new
    res_a = expander.expand_with_spans(outer_def, outer_call, "caller.cr", real_file, outer_file)
    res_a.ok?.should be_true
    text_a = res_a.text.not_nil!
    map_a = res_a.span_map.not_nil!

    # Parse A's output and expand the nested `inner` call against virtual_file.
    inner_call = MacroSpec.parse_root(text_a).named_child(0).not_nil!
    res_b = expander.expand_with_spans(inner_def, inner_call, "<virtual>", virtual_file, inner_file)
    res_b.ok?.should be_true
    text_b = res_b.text.not_nil!
    map_b = res_b.span_map.not_nil!

    composed = map_a.compose(map_b, virtual_file)

    # No segment or call_file may still reference virtual_file.
    composed.call_file.should eq real_file
    composed.call_range.should eq outer_call.range
    composed.segments.none? { |s| s.file == virtual_file }.should be_true

    # `MyNode` maps through both expansions to the exact bytes in caller_src.
    out_name = byte_range_of(text_b, "MyNode")
    src_file, src_range, kind = composed.to_source(out_name)
    src_file.should eq real_file
    kind.should eq Macros::SpanKind::Exact
    src_range.should eq byte_range_of(caller_src, "MyNode")
    slice_range(caller_src, src_range).should eq "MyNode"

    # `def foo ... end` maps through both {{yield}} layers to caller_src.
    def_src = "def foo\n    bar\n  end"
    out_def = byte_range_of(text_b, def_src)
    src_file, src_range, kind = composed.to_source(out_def)
    src_file.should eq real_file
    kind.should eq Macros::SpanKind::Exact
    src_range.should eq byte_range_of(caller_src, def_src)
    slice_range(caller_src, src_range).should eq def_src

    # `yield_exact_segments` preserves from_yield and real_file.
    y_segs = composed.yield_exact_segments
    y_segs.size.should eq 1
    y_segs.first.file.should eq real_file
    y_segs.first.from_yield.should be_true
    slice_range(caller_src, TextRange.new(y_segs.first.src_start, y_segs.first.src_end)).should eq "#{def_src}\n"

    # Inner macro's MacroDef segments remain attributed to inner_file.
    composed.segments.any? { |s| s.kind.macro_def? && s.file == inner_file }.should be_true
  end

  it "composes nested macro call written directly inside outer {{yield}}" do
    outer_src = <<-CR
      macro outer(name, &block)
        module {{name}}
          {{yield}}
        end
      end
      CR
    inner_src = <<-CR
      macro inner(cls, &block)
        class {{cls}}
          {{yield}}
        end
      end
      CR
    caller_src = <<-CR
      outer Top do
        inner Sub do
          def work; end
        end
      end
      CR

    real_file = FileId.new(20_u32)
    macro_file = FileId.new(21_u32)
    virtual_file = FileId.new(8888_u32)

    outer_def = MacroSpec.find_macro_def(outer_src, "outer")
    inner_def = MacroSpec.find_macro_def(inner_src, "inner")
    outer_call = MacroSpec.parse_root(caller_src).named_child(0).not_nil!

    expander = Macros::Expander.new
    res_a = expander.expand_with_spans(outer_def, outer_call, "caller.cr", real_file, macro_file)
    text_a = res_a.text.not_nil!
    map_a = res_a.span_map.not_nil!

    # Locate the `inner Sub do ... end` call node inside A's expanded tree.
    inner_call : Syntax::Node? = nil
    MacroSpec.parse_root(text_a).walk do |n|
      if n.kind.call? && n.field_text(Syntax::Field::Method) == "inner"
        inner_call = n
        false
      else
        true
      end
    end
    ic = inner_call.not_nil!

    res_b = expander.expand_with_spans(inner_def, ic, "<virtual>", virtual_file, macro_file)
    text_b = res_b.text.not_nil!
    composed = map_a.compose(res_b.span_map.not_nil!, virtual_file)

    # Because `inner Sub do ... end` was verbatim inside outer's yield, composed.call_range is exact!
    composed.call_file.should eq real_file
    composed.call_range.should eq byte_range_of(caller_src, "inner Sub do\n    def work; end\n  end")

    # Both `Sub` and `def work; end` map 1-to-1 to caller_src.
    f1, r1, k1 = composed.to_source(byte_range_of(text_b, "Sub"))
    f1.should eq real_file
    k1.should eq Macros::SpanKind::Exact
    r1.should eq byte_range_of(caller_src, "Sub")

    f2, r2, k2 = composed.to_source(byte_range_of(text_b, "def work; end"))
    f2.should eq real_file
    k2.should eq Macros::SpanKind::Exact
    r2.should eq byte_range_of(caller_src, "def work; end")
  end

  it "shifts source offsets for a single file via shift_source" do
    file_a = FileId.new(1_u32)
    file_b = FileId.new(2_u32)

    segs = [
      Macros::SpanSegment.new(0_u32, 6_u32, file_b, 10_u32, 16_u32, Macros::SpanKind::MacroDef),
      Macros::SpanSegment.new(6_u32, 12_u32, file_a, 20_u32, 26_u32, Macros::SpanKind::Exact),
      Macros::SpanSegment.new(12_u32, 22_u32, file_a, 40_u32, 50_u32, Macros::SpanKind::Exact, from_yield: true),
    ]
    map = Macros::SpanMap.new(file_a, TextRange.new(15_u32, 60_u32), segs)

    # Positive shift after offset 30: call_range.end and third segment shift; earlier offsets stay put.
    shifted = map.shift_source(file_a, 5_i64, after: 30_u32)
    shifted.call_range.should eq TextRange.new(15_u32, 65_u32)
    shifted.segments[0].should eq segs[0] # file_b untouched
    shifted.segments[1].src_start.should eq 20_u32
    shifted.segments[1].src_end.should eq 26_u32
    shifted.segments[2].src_start.should eq 45_u32
    shifted.segments[2].src_end.should eq 55_u32

    # Negative shift clamps safely to 0 without underflow.
    clamped = map.shift_source(file_a, -100_i64, after: 0_u32)
    clamped.call_range.should eq TextRange.new(0_u32, 0_u32)
    clamped.segments[0].should eq segs[0] # file_b untouched
    clamped.segments[1].src_start.should eq 0_u32
    clamped.segments[1].src_end.should eq 0_u32
    clamped.segments[2].src_start.should eq 0_u32
    clamped.segments[2].src_end.should eq 0_u32
  end

  it "never merges distinct Exact segments and skips empty segments in SpanRecorder" do
    file = FileId.new(1_u32)
    rec = Macros::SpanRecorder.new
    rec.record(0_u32, 0_u32, file, 0_u32, 0_u32, Macros::SpanKind::Exact)
    rec.record(0_u32, 4_u32, file, 10_u32, 14_u32, Macros::SpanKind::Exact)
    rec.record(4_u32, 8_u32, file, 30_u32, 34_u32, Macros::SpanKind::Exact)
    map = rec.finish(file, TextRange.new(0_u32, 50_u32))

    map.segments.size.should eq 2
    _, r1, k1 = map.to_source(TextRange.new(0_u32, 4_u32))
    k1.should eq Macros::SpanKind::Exact
    r1.should eq TextRange.new(10_u32, 14_u32)

    _, r2, k2 = map.to_source(TextRange.new(4_u32, 8_u32))
    k2.should eq Macros::SpanKind::Exact
    r2.should eq TextRange.new(30_u32, 34_u32)

    # Spanning across the two distinct Exact segments falls back to CallSite.
    _, r3, k3 = map.to_source(TextRange.new(2_u32, 6_u32))
    k3.should eq Macros::SpanKind::CallSite
    r3.should eq TextRange.new(0_u32, 50_u32)
  end

  it "returns a failed SpanResult on macro error" do
    macro_def = MacroSpec.find_macro_def("macro bad()\n  {% raise \"boom\" %}\nend", "bad")
    call_node = MacroSpec.parse_root("bad").named_child(0).not_nil!
    res = Macros::Expander.new.expand_with_spans(macro_def, call_node, "caller.cr", FileId.new(1_u32))

    res.ok?.should be_false
    res.text.should be_nil
    res.span_map.should be_nil
    res.failure.not_nil!.message.should contain "boom"
  end

  it "shifts caller segments independently of unmoved macro-def segments" do
    file = FileId.new(1_u32)
    other = FileId.new(2_u32)
    segs = [
      Macros::SpanSegment.new(0_u32, 4_u32, file, 10_u32, 14_u32, Macros::SpanKind::MacroDef),
      Macros::SpanSegment.new(4_u32, 8_u32, file, 40_u32, 44_u32, Macros::SpanKind::CallSite),
      Macros::SpanSegment.new(8_u32, 12_u32, file, 50_u32, 54_u32, Macros::SpanKind::Exact),
      Macros::SpanSegment.new(12_u32, 16_u32, other, 1_u32, 5_u32, Macros::SpanKind::MacroDef),
    ]
    map = Macros::SpanMap.new(file, TextRange.new(100_u32, 120_u32), segs)
    shifted = map.shift_by_kind(file, 5_i64, 0_i64)
    shifted.call_range.should eq TextRange.new(105_u32, 125_u32)
    shifted.segments[0].src_start.should eq 10_u32
    shifted.segments[0].src_end.should eq 14_u32
    shifted.segments[0].kind.macro_def?.should be_true
    shifted.segments[1].src_start.should eq 45_u32
    shifted.segments[1].src_end.should eq 49_u32
    shifted.segments[2].src_start.should eq 55_u32
    shifted.segments[2].src_end.should eq 59_u32
    shifted.segments[3].should eq segs[3]
  end

  it "retags synthesized macro-def segments onto the generated macro's real range" do
    virtual = FileId.new(UInt32::MAX)
    real = FileId.new(3_u32)
    segs = [
      Macros::SpanSegment.new(0_u32, 6_u32, virtual, 0_u32, 6_u32, Macros::SpanKind::MacroDef),
      Macros::SpanSegment.new(6_u32, 9_u32, real, 20_u32, 23_u32, Macros::SpanKind::CallSite),
    ]
    map = Macros::SpanMap.new(real, TextRange.new(20_u32, 23_u32), segs)
    tagged = map.retag_macro_defs(virtual, real, TextRange.new(80_u32, 100_u32))
    tagged.segments[0].file.should eq real
    tagged.segments[0].src_start.should eq 80_u32
    tagged.segments[0].src_end.should eq 100_u32
    tagged.segments[0].kind.macro_def?.should be_true
    tagged.segments[1].should eq segs[1]
  end
end
