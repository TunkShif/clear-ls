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
