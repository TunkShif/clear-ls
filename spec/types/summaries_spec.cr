require "../spec_helper"

include ClearLS

require "../support/prelude"

# Summaries are keyed on each def's own text and invalidated along the
# summary-to-summary read graph. These specs drive the real `Typing` over a
# real `DefMap`, then edit bodies through `VFS#change` and check what the
# next inference sees.
private def summaries_fixture
  parser = Syntax::Parser.new
  map = Semantics::DefMap.new(Set(String).new)

  # Same byte length as `422`: edits here swap text without moving later
  # items, so the DefMap's ranges (not rebuilt by this spec) stay valid.
  lib_src = "def c\n  7\nend\n\ndef a\n  422\nend\n"
  main = "def b\n  a\nend\n\ndef caller\n  v = b\n  w = c\n  v\nend\n"

  vfs = VFS.new
  lib_uri = "file:///lib.cr"
  main_uri = "file:///main.cr"
  lib_id = vfs.id_for(lib_uri)
  main_id = vfs.id_for(main_uri)
  # The prelude gets an id of its own: VFS numbers files from 0.
  prelude_id = FileId.new(Math.max(lib_id.value, main_id.value) + 1)
  map.add_file(prelude_id, Items::Lower.lower(parser.parse(PRELUDE)))
  map.add_file(lib_id, Items::Lower.lower(parser.parse(lib_src)))
  map.add_file(main_id, Items::Lower.lower(parser.parse(main)))

  typing = IDE::Typing.new(map, vfs)
  vfs.open(lib_uri, lib_src, 1_i64)
  state = vfs.open(main_uri, main, 1_i64)
  {vfs, typing, state, lib_uri, lib_src}
end

# Infers the `caller` body and returns the type of its local *name*.
private def caller_local(typing, state, name : String) : String
  bodies = IDE::Bodies.new(state)
  off = state.text.byte_index("  v = b").not_nil!.to_u32
  body, inf = typing.infer_at(state, bodies, off).not_nil!
  b = body.bindings.find! { |x| x.name == name }
  typing.table.to_s(inf.binding_type(b.id))
end

describe "Types::Summaries invalidation" do
  it "keeps unchanged defs and drops readers of an edited def" do
    vfs, typing, state, lib_uri, lib_src = summaries_fixture

    caller_local(typing, state, "v").should eq "Int32"
    cached = typing.summaries.size
    cached.should be >= 3

    # Body-only edit of `c`: its own summary is dropped, `a` and `b` stay.
    edited = vfs.change(lib_uri, 2, [{nil.as(LineCol?), nil.as(LineCol?), lib_src.sub("7", "8")}], PositionEncoding::UTF16)
    typing.invalidate_summaries(edited.id)
    typing.summaries.invalidated.should eq 1
    typing.summaries.size.should eq cached - 1

    # Body-only edit of `a`, which `b` read: both are dropped.
    after = vfs.change(lib_uri, 3, [{nil.as(LineCol?), nil.as(LineCol?), lib_src.sub("422", %("s"))}], PositionEncoding::UTF16)
    typing.invalidate_summaries(after.id)
    typing.summaries.invalidated.should eq 3
    typing.summaries.size.should eq cached - 3
  end

  it "re-infers a reader against the edited def's new type" do
    vfs, typing, state, lib_uri, lib_src = summaries_fixture
    caller_local(typing, state, "v").should eq "Int32"

    edited = vfs.change(lib_uri, 2, [{nil.as(LineCol?), nil.as(LineCol?), lib_src.sub("422", %("s"))}], PositionEncoding::UTF16)
    typing.invalidate_summaries(edited.id)
    # `a` now returns String; `b` must not answer from its stale summary.
    caller_local(typing, state, "v").should eq "String"
  end
end

# A mutual recursion re-walked from each call site used to recompute each
# inner member once per path (an exponential blow-up: `def interpret` in
# `macros/methods.cr` computed 17,152 summaries for 313 distinct
# (def, ancestors) pairs). A cut result is memoized for the ancestors it
# was computed under.
private def cycle_fixture
  parser = Syntax::Parser.new
  map = Semantics::DefMap.new(Set(String).new)
  prelude_id = FileId.new(0_u32)
  map.add_file(prelude_id, Items::Lower.lower(parser.parse(PRELUDE)))

  # ping -> pong -> ping, each also returning an Int32 on the way out, and
  # `entry` calling both so each is reached from several paths.
  src = <<-CR
    def ping(n : Int32)
      return 0 if n <= 0
      pong(n - 1) + 1
    end

    def pong(n : Int32)
      return 1 if n <= 0
      ping(n - 1) + 2
    end

    def entry
      a = ping(3)
      b = pong(3)
      a + b
    end
    CR

  vfs = VFS.new
  uri = "file:///cycle.cr"
  id = vfs.id_for(uri)
  map.add_file(id, Items::Lower.lower(parser.parse(src)))
  typing = IDE::Typing.new(map, vfs)
  state = vfs.open(uri, src, 1_i64)
  {vfs, typing, state, uri, src}
end

describe "Types::Summaries cycle cut reuse" do
  it "does not recompute a cycle member once per path" do
    _, typing, state, _, _ = cycle_fixture
    bodies = IDE::Bodies.new(state)
    off = state.text.byte_index("  a = ping").not_nil!.to_u32

    typing.infer_at(state, bodies, off)
    # Three defs, each summarised a handful of times; the blow-up produced
    # thousands. Bound it well below the exponential count.
    typing.summaries.computed.should be < 100
    typing.summaries.cut_hits.should be > 0
  end

  it "returns the same type as an uncut recomputation" do
    vfs, typing, state, uri, src = cycle_fixture
    bodies = IDE::Bodies.new(state)
    off = state.text.byte_index("  a = ping").not_nil!.to_u32
    _, inf = typing.infer_at(state, bodies, off).not_nil!
    body = bodies.at(off).not_nil!
    b = body.bindings.find! { |x| x.name == "a" }
    typing.table.to_s(inf.binding_type(b.id)).should eq "Int32"

    # A fresh Typing has an empty cut cache: it recomputes from scratch and
    # must agree.
    fresh = IDE::Typing.new(typing.def_map, vfs)
    _, inf2 = fresh.infer_at(state, IDE::Bodies.new(state), off).not_nil!
    b2 = IDE::Bodies.new(state).at(off).not_nil!.bindings.find! { |x| x.name == "a" }
    fresh.table.to_s(inf2.binding_type(b2.id)).should eq "Int32"
  end

  it "drops a cut result when the def it came from is edited" do
    vfs, typing, state, uri, src = cycle_fixture
    bodies = IDE::Bodies.new(state)
    off = state.text.byte_index("  a = ping").not_nil!.to_u32
    typing.infer_at(state, bodies, off)
    typing.summaries.cut_stored.should be > 0

    # `pong` no longer takes part in the recursion, so `ping`'s summary
    # changes. The pre-edit cut result must not be served.
    edited_src = src.sub("ping(n - 1) + 2", %("s"))
    edited = vfs.change(uri, 2, [{nil.as(LineCol?), nil.as(LineCol?), edited_src}], PositionEncoding::UTF16)
    typing.invalidate_summaries(edited.id)

    # The incremental answer must equal a from-scratch one: that is what a
    # stale cut result would break.
    incremental = local_types(typing, edited, off)
    fresh = IDE::Typing.new(typing.def_map, vfs)
    scratch = local_types(fresh, edited, off)
    incremental.should eq scratch
  end
end

# Type of every local of the body at *off*, as `name => type`.
private def local_types(typing, state, off : UInt32) : Hash(String, String)
  bodies = IDE::Bodies.new(state)
  body, inf = typing.infer_at(state, bodies, off).not_nil!
  result = {} of String => String
  body.bindings.each do |b|
    next unless b.kind.local? || b.kind.block_arg?
    result[b.name] = typing.table.to_s(inf.binding_type(b.id))
  end
  result
end
