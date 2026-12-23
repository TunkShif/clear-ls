require "../support/feature_client"

describe "clearLs/memoryStats" do
  it "reports OS, GC, libc, VFS, body cache, index, and typing attribution" do
    c = FeatureClient.new({
      "shard.yml"   => "name: demo\nversion: 0.1.0\n",
      "src/demo.cr" => "def compute(n : Int32)\n  x = n + 1\n  x\nend\n",
      "src/util.cr" => "def helper\n  42\nend\n",
    })
    begin
      u = c.open("src/demo.cr")
      c.request("textDocument/inlayHint", {
        textDocument: {uri: u},
        range:        {start: {line: 0, character: 0}, end: {line: 4, character: 0}},
      })

      r = c.request("clearLs/memoryStats", {} of String => String)
      r["gc"]["heap_size"].as_i64.should be > 0
      r["gc"]["live_bytes"].as_i64.should be >= 0
      r["trees_live"].as_i64.should be >= 1
      r["vfs"]["open_overlays"].as_i.should eq 1
      r["vfs"]["files_total"].as_i.should be >= 1
      r["body_cache"]["files"].as_i.should be >= 1
      r["body_cache"]["bodies"].as_i.should be >= 1
      r["indexes"].as_a.size.should eq 1
      r["indexes"][0]["entries"].as_i.should be >= 2
      r["indexes"][0]["view_stats"]["project"].as_i.should eq 1
      r["typings"]["count"].as_i.should eq 1
      r["typings"]["entries"][0]["results_total"].as_i.should be >= 1
      r["typings"]["entries"][0]["results_stale"].as_i.should eq 0
      r["stages"].raw.should be_nil

      # Body-only edit bumps revision without rebuilding DefMap; stale
      # revisions are evicted from Typing#@results on didChange.
      c.notify("textDocument/didChange", {
        textDocument:   {uri: u, version: 2},
        contentChanges: [{text: "def compute(n : Int32)\n  x = n + 2\n  x\nend\n"}],
      })
      c.request("textDocument/inlayHint", {
        textDocument: {uri: u},
        range:        {start: {line: 0, character: 0}, end: {line: 4, character: 0}},
      })

      after_edit = c.request("clearLs/memoryStats", {} of String => String)
      after_edit["typings"]["entries"][0]["results_stale"].as_i.should eq 0
      after_edit["typings"]["entries"][0]["results_total"].as_i.should be >= 1

      # Closing drops the overlay without pinning the closed file in VFS#@disk,
      # and reverts any unsaved edits back to disk in the index.
      c.notify("textDocument/didClose", {textDocument: {uri: u}})
      after_close = c.request("clearLs/memoryStats", {} of String => String)
      after_close["vfs"]["open_overlays"].as_i.should eq 0
      after_close["vfs"]["disk_loaded"].as_i.should eq 0
      after_close["vfs"]["disk_cache"].as_i.should eq 0

      # Explicit gc + trim reports stage snapshots.
      staged = c.request("clearLs/memoryStats", {gc: true, trim: true})
      stages = staged["stages"]
      stages["before"]["gc"]["heap_size"].as_i64.should be > 0
      stages["after_gc"]["gc"]["gc_no"].as_i64.should be >= stages["before"]["gc"]["gc_no"].as_i64
      stages["after_trim"]["trees_live"].as_i64.should be >= 0

      # Per-method timing and capturing_names rebuild counter.
      perf = c.request("clearLs/perfStats", {} of String => String)
      perf["methods"]["textDocument/inlayHint"]["count"].as_i64.should eq 2
      perf["methods"]["textDocument/inlayHint"]["max_ms"].as_f.should be >= 0.0
      perf["capturing_names_rebuilds"].as_i64.should be >= 0
      perf["indexes"].as_a.size.should eq 1

      # Reset clears accumulated method counters.
      c.request("clearLs/perfStats", {reset: true})
      after_reset = c.request("clearLs/perfStats", {} of String => String)
      after_reset["methods"].as_h.empty?.should be_true
    ensure
      c.cleanup
    end
  end

  it "caches immutable InferResult values and bounds Typing#@results with an LRU" do
    vfs = VFS.new
    state = vfs.open("file:///demo.cr", "def a\n  x = 1\n  x\nend\n\ndef b\n  y = \"hi\"\n  y\nend\n\ndef c\n  z = true\n  z\nend\n", 1)
    map = Semantics::DefMap.new
    typing = IDE::Typing.new(map, vfs, max_results: 2)
    bodies = IDE::Bodies.new(state)

    ba = bodies.at(state.text.index("x = 1").not_nil!.to_u32).not_nil!
    bb = bodies.at(state.text.index("y = ").not_nil!.to_u32).not_nil!
    bc = bodies.at(state.text.index("z = ").not_nil!.to_u32).not_nil!

    ia = typing.infer_body(state, ba)
    ia.should be_a(Types::InferResult)
    ia.return_type.should_not eq typing.table.no_return

    ib = typing.infer_body(state, bb)
    # Refresh ba so bb is least recently used when bc is inserted.
    typing.infer_body(state, ba).should be(ia)
    typing.infer_body(state, bc)

    typing.memory_stats[:results_total].should eq 2
    typing.infer_body(state, ba).should be(ia)
    typing.infer_body(state, bb).should_not be(ib)
  end

  it "shares and bounds def-range parses in Typing::SourceCache" do
    vfs = VFS.new
    fid = vfs.id_for("file:///shared.cr")
    src = "def a; 1; end\ndef b; 2; end\ndef c; 3; end\n"
    ra = TextRange.new(0_u32, 13_u32)
    rb = TextRange.new(14_u32, 27_u32)
    rc = TextRange.new(28_u32, 41_u32)

    cache = IDE::Typing::SourceCache.new(max_trees: 2, max_full_trees: 1, max_texts: 2)
    ta = cache.parsed_range({fid, 0_u64, ra}, src)
    tb = cache.parsed_range({fid, 0_u64, rb}, src)
    # Refresh ra so rb is evicted when rc is added.
    cache.parsed_range({fid, 0_u64, ra}, src).should be(ta)
    cache.parsed_range({fid, 0_u64, rc}, src)

    cache.memory_stats[:trees].should eq 2
    cache.parsed_range({fid, 0_u64, ra}, src).should be(ta)
    cache.parsed_range({fid, 0_u64, rb}, src).should_not be(tb)

    cache.evict_file(fid)
    cache.memory_stats[:trees].should eq 0
  end

  it "caches capturing_names per DefMap without cross-view rebuild thrashing" do
    vfs = VFS.new
    src = "def with_cb(&block : Int32 -> Int32)\n  block.call(1)\nend\n\ndef run\n  with_cb { |x| x + 1 }\nend\n"
    state = vfs.open("file:///cap.cr", src, 1)
    bodies = IDE::Bodies.new(state)
    body = bodies.at(src.index("with_cb {").not_nil!.to_u32).not_nil!

    m1 = Semantics::DefMap.new
    m2 = Semantics::DefMap.new
    t1 = IDE::Typing.new(m1, vfs)
    t2 = IDE::Typing.new(m2, vfs)

    before = Types::Infer.capturing_names_rebuilds
    t1.infer_body(state, body)
    t2.infer_body(state, body)
    after_first = Types::Infer.capturing_names_rebuilds
    (after_first - before).should eq 2

    # Alternating between the two views reuses each DefMap's cached set.
    t1.evict_file(state.id)
    t2.evict_file(state.id)
    t1.infer_body(state, body)
    t2.infer_body(state, body)
    Types::Infer.capturing_names_rebuilds.should eq after_first
  end

  it "reuses complete CallFacts in References without loading closed files into VFS" do
    dir = File.tempname("clear_ls_refs_fastpath")
    Dir.mkdir_p(File.join(dir, "src"))
    begin
      File.write(File.join(dir, "shard.yml"), "name: demo\nversion: 0.1.0\ntargets:\n  demo:\n    main: src/a.cr\n")
      a_path = File.join(dir, "src/a.cr")
      b_path = File.join(dir, "src/b.cr")
      File.write(a_path, "require \"./b\"\nclass Foo\n  def ping\n    1\n  end\nend\n")
      File.write(b_path, "def caller_fn(f : Foo)\n  f.ping\nend\n")

      vfs = VFS.new
      proj = Workspace::Project.new(dir, [] of String, nil, nil, "x86_64-unknown-linux-gnu")
      idx = Workspace::Index.new(proj, vfs).tap(&.load(workers: 1))
      a_uri = VFS.uri_for(a_path)
      b_uri = VFS.uri_for(b_path)
      a_state = vfs.open(a_uri, File.read(a_path), 1)
      b_id = vfs.id_for(b_uri)

      typing = IDE::Typing.new(idx.def_map, vfs)
      # Simulate background warm-up on closed file b.cr via transient read.
      b_state = vfs.read_transient(b_uri).not_nil!
      b_bodies = IDE::Bodies.new(b_state)
      typing.body_call_facts(b_state, b_bodies.file_body)
      b_state.tree.walk_code do |n|
        typing.call_facts(b_state, b_bodies, n.start_byte + 1) if n.kind.method_def?
        true
      end
      typing.mark_call_facts_complete(b_id, b_state.revision)
      vfs.file?(b_uri).should be_nil

      context_calls = [] of FileId
      refs = IDE::References.new(
        idx,
        ->(fid : FileId) {
          context_calls << fid
          st = vfs.file_by_id?(fid) || vfs.load(vfs.uri(fid)) || return nil
          IDE::References::Context.new(st, IDE::Bodies.new(st), typing)
        },
        typing_for: ->(_fid : FileId) : IDE::Typing? { typing },
      )
      a_ctx = IDE::References::Context.new(a_state, IDE::Bodies.new(a_state), typing)
      target = refs.target_at(a_ctx, a_state.text.index("ping").not_nil!.to_u32).not_nil!
      found = refs.find(target, a_state.id)

      # Found call in b.cr without invoking context_for(b_id) or pinning b.cr in VFS.
      found.any? { |r| r.file == b_id && r.exact && !r.declaration }.should be_true
      context_calls.should_not contain(b_id)
      vfs.file?(b_uri).should be_nil

      # Modifying b.cr on disk invalidates the fast path and falls back to disk.
      File.write(b_path, "def caller_fn(f : Foo)\n  f.ping\n  f.ping\nend\n")
      found_after = refs.find(target, a_state.id)
      found_after.count { |r| r.file == b_id && r.exact && !r.declaration }.should eq 2
      context_calls.should contain(b_id)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "disposes transient Syntax::Tree instances deterministically and idempotently" do
    parser = Syntax::Parser.new
    begin
      before = Syntax::Tree.live_count
      t1 = parser.parse("def f; 1; end\n")
      Syntax::Tree.live_count.should eq before + 1

      # reparse disposes its intermediate edited copy immediately.
      t2 = parser.reparse(t1, [Syntax::TextEdit.new(TextRange.new(7_u32, 8_u32), "2")])
      Syntax::Tree.live_count.should eq before + 2

      t1.dispose
      t1.dispose # idempotent
      t2.dispose
      Syntax::Tree.live_count.should eq before
    ensure
      parser.dispose
    end
  end
end
