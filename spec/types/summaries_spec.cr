require "../spec_helper"
require "file_utils"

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
    typing.summaries.uncached.should eq 0
    typing.summaries.cut_hits.should be > 0
  end

  it "commits all cycle members so direct calls to inner members hit the cache" do
    _, typing, state, _, _ = cycle_fixture
    bodies = IDE::Bodies.new(state)
    off = state.text.byte_index("  a = ping").not_nil!.to_u32
    typing.infer_at(state, bodies, off)

    cached_before = typing.summaries.size
    cached_before.should be >= 2
    computed_before = typing.summaries.computed
    typing.evict_file(state.id)
    local_types(typing, state, off).should eq({"a" => "Int32", "b" => "Int32"})
    typing.summaries.computed.should eq computed_before
  end

  it "converges mutual recursion to a fixed point across passes" do
    parser = Syntax::Parser.new
    map = Semantics::DefMap.new(Set(String).new)
    map.add_file(FileId.new(0_u32), Items::Lower.lower(parser.parse(PRELUDE)))

    src = <<-CR
      def alpha(n : Int32)
        n <= 0 ? "ok" : beta(n - 1)
      end

      def beta(n : Int32)
        n <= 0 ? 42 : alpha(n - 1)
      end

      def entry
        x = alpha(2)
        y = beta(2)
        {x, y}
      end
      CR
    vfs = VFS.new
    uri = "file:///fp.cr"
    id = vfs.id_for(uri)
    map.add_file(id, Items::Lower.lower(parser.parse(src)))
    typing = IDE::Typing.new(map, vfs)
    state = vfs.open(uri, src, 1_i64)
    off = src.byte_index("x = alpha").not_nil!.to_u32

    got = local_types(typing, state, off)
    got["x"].should eq "Int32 | String"
    got["y"].should eq "Int32 | String"
    typing.summaries.scc_iterations.should be > 0
    typing.summaries.uncached.should eq 0
  end

  it "handles 4-def multi-path mutual cycles in O(nodes) computations and commits all members" do
    parser = Syntax::Parser.new
    map = Semantics::DefMap.new(Set(String).new)
    map.add_file(FileId.new(0_u32), Items::Lower.lower(parser.parse(PRELUDE)))

    src = <<-CR
      def n1(k : Int32)
        return 1 if k <= 0
        k.even? ? n2(k - 1) : n3(k - 1)
      end

      def n2(k : Int32)
        return "two" if k <= 0
        k.even? ? n3(k - 1) : n4(k - 1)
      end

      def n3(k : Int32)
        k.even? ? n4(k - 1) : n1(k - 1)
      end

      def n4(k : Int32)
        k.even? ? n1(k - 1) : n2(k - 1)
      end

      def driver
        a = n1(4)
        b = n2(4)
        c = n3(4)
        d = n4(4)
        {a, b, c, d}
      end
      CR
    vfs = VFS.new
    uri = "file:///diamond.cr"
    id = vfs.id_for(uri)
    map.add_file(id, Items::Lower.lower(parser.parse(src)))
    typing = IDE::Typing.new(map, vfs)
    state = vfs.open(uri, src, 1_i64)
    off = src.byte_index("a = n1").not_nil!.to_u32

    got = local_types(typing, state, off)
    got.values.uniq.should eq ["Int32 | String"]
    typing.summaries.computed.should be < 30
    typing.summaries.uncached.should eq 0
    typing.summaries.size.should be >= 4
  end

  it "terminates cleanly on recursive generic growth" do
    parser = Syntax::Parser.new
    map = Semantics::DefMap.new(Set(String).new)
    map.add_file(FileId.new(0_u32), Items::Lower.lower(parser.parse(PRELUDE)))

    src = <<-CR
      def wrap(x, n : Int32)
        n <= 0 ? x : wrap([x], n - 1)
      end

      def caller
        r = wrap(1, 5)
        r
      end
      CR
    vfs = VFS.new
    uri = "file:///grow.cr"
    id = vfs.id_for(uri)
    map.add_file(id, Items::Lower.lower(parser.parse(src)))
    typing = IDE::Typing.new(map, vfs)
    state = vfs.open(uri, src, 1_i64)
    off = src.byte_index("r = wrap").not_nil!.to_u32

    got = local_types(typing, state, off)
    got.has_key?("r").should be_true
    typing.summaries.computed.should be < 50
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

private def with_summaries_index(files : Hash(String, String), &)
  root = File.tempname("clear-ls-sum")
  all_files = {
    "shard.yml"      => "name: sum\ntargets:\n  sum:\n    main: src/main.cr\n",
    "src/prelude.cr" => PRELUDE,
  }.merge(files)
  all_files.each do |rel, text|
    full = File.join(root, rel)
    Dir.mkdir_p(File.dirname(full))
    File.write(full, text)
  end
  vfs = VFS.new
  proj = Workspace::Project.new(root, ["lib"], nil, nil, "x86_64-unknown-linux-gnu")
  idx = Workspace::Index.new(proj, vfs)
  idx.load(workers: 1)
  yield idx, vfs, root
ensure
  FileUtils.rm_rf(root) if root
end

describe "Types::Summaries shift-awareness, bounded shapes, and in-place def edits" do
  it "keeps shifted unchanged defs cached across byte-length-changing body edits" do
    lib_src = <<-CR
      def first
        1
      end

      def shifted(x : Int32)
        x + 1
      end
      CR
    main_src = <<-CR
      require "./prelude"
      require "./lib"

      def use_first
        a = first
        a
      end

      def use_shifted
        b = shifted(2)
        b
      end
      CR

    with_summaries_index({"src/lib.cr" => lib_src, "src/main.cr" => main_src}) do |idx, vfs, root|
      lib_uri = VFS.uri_for(File.join(root, "src/lib.cr"))
      main_uri = VFS.uri_for(File.join(root, "src/main.cr"))
      vfs.open(lib_uri, lib_src, 1)
      main_state = vfs.open(main_uri, main_src, 1)

      typing = IDE::Typing.new(idx.def_map, vfs)
      off_first = main_src.byte_index("a = first").not_nil!.to_u32
      off_shifted = main_src.byte_index("b = shifted").not_nil!.to_u32

      local_types(typing, main_state, off_first)["a"].should eq "Int32"
      local_types(typing, main_state, off_shifted)["b"].should eq "Int32"
      cached_before = typing.summaries.size
      cached_before.should be >= 2

      # Grow `first`'s body so `shifted` shifts downward in bytes.
      edited_lib = lib_src.sub("  1\n", "  1000000 + 2000000\n")
      edited_state = vfs.change(lib_uri, 2, [{nil, nil, edited_lib}], PositionEncoding::UTF16)
      changed, changes = idx.update_with_changes(edited_state)
      changed.should be_false
      changes.should be_nil
      idx.rebuilds.should eq 1

      typing.invalidate_summaries(edited_state.id)
      typing.summaries.invalidated.should eq 1
      typing.summaries.size.should eq cached_before - 1

      # Evict main_state's body result so inferring `use_shifted` re-enters
      # `Summaries` and proves `shifted` hit the cache despite moving.
      typing.evict_file(main_state.id)
      computed_before = typing.summaries.computed
      hits_before = typing.summaries.hits
      local_types(typing, main_state, off_shifted)["b"].should eq "Int32"
      typing.summaries.computed.should eq computed_before
      typing.summaries.hits.should be > hits_before
    end
  end

  it "does not leak @shapes past MAX_SHAPES or hit MAX_TOTAL across repeated edits" do
    src = <<-CR
      require "./prelude"

      def id_val(x)
        x
      end

      def caller_int
        a = id_val(1)
        a
      end

      def caller_str
        b = id_val("hi")
        b
      end
      CR

    with_summaries_index({"src/main.cr" => src}) do |idx, vfs, root|
      uri = VFS.uri_for(File.join(root, "src/main.cr"))
      state = vfs.open(uri, src, 1)
      typing = IDE::Typing.new(idx.def_map, vfs)

      25.times do |i|
        edited_text = src.sub("def id_val(x)\n  x\nend", "def id_val(x)\n  #{" " * (i + 1)}x\nend")
        state = vfs.change(uri, (i + 2).to_i64, [{nil, nil, edited_text}], PositionEncoding::UTF16)
        changed, _ = idx.update_with_changes(state)
        changed.should be_false
        typing.evict_file(state.id, keep_revision: state.revision)
        typing.invalidate_summaries(state.id)

        off_int = state.text.byte_index("a = id_val").not_nil!.to_u32
        local_types(typing, state, off_int)["a"].should eq "Int32"
      end

      # Without @shapes cleanup in drop_key_metadata, the 25 old Key fingerprints
      # would exhaust MAX_SHAPES=16 and degrade id_val("hi") to unknown.
      off_str = state.text.byte_index("b = id_val").not_nil!.to_u32
      local_types(typing, state, off_str)["b"].should eq "String"
    end
  end

  it "invalidates callers across in-place def add, rename, signature edit, removal, self.new, and super" do
    app_src = <<-CR
      class Alt
      end

      class Parent
        def greet
          1
        end
      end

      class Child < Parent
        def greet
          super
        end
      end

      class Box
      end

      def helper
        1
      end

      def untouched
        true
      end
      CR

    main_src = <<-CR
      require "./prelude"
      require "./app"

      def wrap_helper
        helper
      end

      def wrap_child
        Child.new.greet
      end

      def wrap_box
        Box.new
      end

      def wrap_untouched
        untouched
      end

      def entry_helper
        h = wrap_helper
        h
      end

      def entry_child
        c = wrap_child
        c
      end

      def entry_box
        b = wrap_box
        b
      end

      def entry_untouched
        u = wrap_untouched
        u
      end
      CR

    with_summaries_index({"src/app.cr" => app_src, "src/main.cr" => main_src}) do |idx, vfs, root|
      app_uri = VFS.uri_for(File.join(root, "src/app.cr"))
      main_uri = VFS.uri_for(File.join(root, "src/main.cr"))
      app_state = vfs.open(app_uri, app_src, 1)
      main_state = vfs.open(main_uri, main_src, 1)

      map = idx.def_map
      rebuilds = idx.rebuilds
      typing = IDE::Typing.new(map, vfs)

      off_h = main_src.byte_index("h = wrap_helper").not_nil!.to_u32
      off_c = main_src.byte_index("c = wrap_child").not_nil!.to_u32
      off_b = main_src.byte_index("b = wrap_box").not_nil!.to_u32
      off_u = main_src.byte_index("u = wrap_untouched").not_nil!.to_u32

      local_types(typing, main_state, off_h)["h"].should eq "Int32"
      local_types(typing, main_state, off_c)["c"].should eq "Int32"
      local_types(typing, main_state, off_b)["b"].should eq "Box"
      local_types(typing, main_state, off_u)["u"].should eq "Bool"

      # 1. Signature edit on `helper`: invalidates `wrap_helper` while keeping `wrap_untouched` cached.
      v2 = app_src.sub("def helper\n  1\nend", "def helper : String\n  \"s\"\nend")
      s2 = vfs.change(app_uri, 2, [{nil, nil, v2}], PositionEncoding::UTF16)
      ch2, dc2 = idx.update_with_changes(s2)
      ch2.should be_false
      idx.rebuilds.should eq rebuilds
      typing.invalidate_summaries(s2.id, removed_items: dc2.try(&.removed_items), changed_names: dc2.try(&.changed_names))

      local_types(typing, main_state, off_h)["h"].should eq "String"
      typing.evict_file(main_state.id)
      computed_before = typing.summaries.computed
      hits_before = typing.summaries.hits
      local_types(typing, main_state, off_u)["u"].should eq "Bool"
      typing.summaries.computed.should eq computed_before
      typing.summaries.hits.should be > hits_before

      # 2. Rename `helper` -> `other_helper` and remove `Parent#greet`? First edit Parent#greet signature (`super` caller).
      v3 = v2.sub("class Parent\n  def greet\n    1\n  end\nend", "class Parent\n  def greet : String\n    \"hi\"\n  end\nend")
      s3 = vfs.change(app_uri, 3, [{nil, nil, v3}], PositionEncoding::UTF16)
      ch3, dc3 = idx.update_with_changes(s3)
      ch3.should be_false
      idx.rebuilds.should eq rebuilds
      typing.invalidate_summaries(s3.id, removed_items: dc3.try(&.removed_items), changed_names: dc3.try(&.changed_names))
      local_types(typing, main_state, off_c)["c"].should eq "String"

      # 3. Add `def self.new : Alt` to `Box` -> `Box.new` callers re-infer via `new`.
      v4 = v3.sub("class Box\nend", "class Box\n  def self.new : Alt\n    Alt.new\n  end\nend")
      s4 = vfs.change(app_uri, 4, [{nil, nil, v4}], PositionEncoding::UTF16)
      ch4, dc4 = idx.update_with_changes(s4)
      ch4.should be_false
      idx.rebuilds.should eq rebuilds
      typing.invalidate_summaries(s4.id, removed_items: dc4.try(&.removed_items), changed_names: dc4.try(&.changed_names))
      local_types(typing, main_state, off_b)["b"].should eq "Alt"

      # 4. Rename `helper` -> `helper_v2` -> `wrap_helper` drops stale String and becomes unknown.
      v5 = v4.sub("def helper : String", "def helper_v2 : String")
      s5 = vfs.change(app_uri, 5, [{nil, nil, v5}], PositionEncoding::UTF16)
      ch5, dc5 = idx.update_with_changes(s5)
      ch5.should be_false
      idx.rebuilds.should eq rebuilds
      typing.invalidate_summaries(s5.id, removed_items: dc5.try(&.removed_items), changed_names: dc5.try(&.changed_names))
      local_types(typing, main_state, off_h)["h"].should eq "?"

      # 5. Re-add `def helper : Bool` -> `wrap_helper` picks it up again.
      v6 = v5 + "\ndef helper : Bool\n  true\nend\n"
      s6 = vfs.change(app_uri, 6, [{nil, nil, v6}], PositionEncoding::UTF16)
      ch6, dc6 = idx.update_with_changes(s6)
      ch6.should be_false
      idx.rebuilds.should eq rebuilds
      typing.invalidate_summaries(s6.id, removed_items: dc6.try(&.removed_items), changed_names: dc6.try(&.changed_names))
      local_types(typing, main_state, off_h)["h"].should eq "Bool"
    end
  end
end
