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

      # Body-only edit bumps revision without rebuilding DefMap, so the
      # earlier revision's Infer remains stale in Typing#@results.
      c.notify("textDocument/didChange", {
        textDocument:   {uri: u, version: 2},
        contentChanges: [{text: "def compute(n : Int32)\n  x = n + 2\n  x\nend\n"}],
      })
      c.request("textDocument/inlayHint", {
        textDocument: {uri: u},
        range:        {start: {line: 0, character: 0}, end: {line: 4, character: 0}},
      })

      after_edit = c.request("clearLs/memoryStats", {} of String => String)
      after_edit["typings"]["entries"][0]["results_stale"].as_i.should be >= 1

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
end
