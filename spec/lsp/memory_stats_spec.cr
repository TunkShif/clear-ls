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

      # Closing falls back to disk parse in VFS#@disk / #@files.
      c.notify("textDocument/didClose", {textDocument: {uri: u}})
      after_close = c.request("clearLs/memoryStats", {} of String => String)
      after_close["vfs"]["open_overlays"].as_i.should eq 0
      after_close["vfs"]["disk_loaded"].as_i.should be >= 1
      after_close["vfs"]["disk_cache"].as_i.should be >= 1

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

  it "compacts cached Infer results and bounds Typing#@results with an LRU" do
    vfs = VFS.new
    state = vfs.open("file:///demo.cr", "def a\n  x = 1\n  x\nend\n\ndef b\n  y = \"hi\"\n  y\nend\n\ndef c\n  z = true\n  z\nend\n", 1)
    map = Semantics::DefMap.new
    typing = IDE::Typing.new(map, vfs, max_results: 2)
    bodies = IDE::Bodies.new(state)

    ba = bodies.at(state.text.index("x = 1").not_nil!.to_u32).not_nil!
    bb = bodies.at(state.text.index("y = ").not_nil!.to_u32).not_nil!
    bc = bodies.at(state.text.index("z = ").not_nil!.to_u32).not_nil!

    ia = typing.infer_body(state, ba)
    ia.cfg?.should be_nil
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
end
