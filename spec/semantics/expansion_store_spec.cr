require "../spec_helper"
require "../../src/clear_ls/semantics/decl_host"

include ClearLS
include ClearLS::Semantics

private def store_site(file : FileId, name : String = "m") : Site
  item = Items::Item.new(Items::ItemKind::Macro, name, TextRange.new(0_u32, 1_u32), TextRange.new(0_u32, 1_u32))
  Site.new(file, item)
end

describe ExpansionStore do
  it "adds expansions, indexes by file, parses trees lazily, and locates CST nodes" do
    store = ExpansionStore.new
    ExpansionStore::MAX_TREES.should eq 256
    store.empty?.should be_true
    store.size.should eq 0

    f0 = FileId.new(0_u32)
    f1 = FileId.new(1_u32)
    text0 = "def foo\n  1 + 2\nend\nX = 42\n"
    sm0 = Macros::SpanMap.new(f0, TextRange.new(0_u32, 5_u32))
    exp0 = store.add(f0, TextRange.new(0_u32, 5_u32), "gen", store_site(f0), text0, sm0, raw_fingerprint: 123_u64)

    text1 = "class Generated\nend\n"
    sm1 = Macros::SpanMap.new(f1, TextRange.new(10_u32, 20_u32))
    exp1 = store.add(f1, TextRange.new(10_u32, 20_u32), "make", store_site(f1), text1, sm1)

    store.empty?.should be_false
    store.size.should eq 2
    store[0_u32].should be exp0
    store[1_u32].should be exp1
    store[2_u32]?.should be_nil
    store.for_file(f0).should eq [exp0]
    store.for_file(f1).should eq [exp1]
    store.for_file(FileId.new(99_u32)).should be_empty

    # Tree is parsed lazily.
    store.tree_cached?(0_u32).should be_false
    tree0 = store.tree_for(0_u32).not_nil!
    store.tree_cached?(0_u32).should be_true
    store.tree_for(0_u32).should be tree0

    # `node_at` finds exact declaration CST nodes in the expanded text.
    def_start = text0.byte_index("def foo").not_nil!.to_u32
    def_end = (text0.byte_index("end").not_nil! + 3).to_u32
    def_node = store.node_at(0_u32, TextRange.new(def_start, def_end)).not_nil!
    def_node.kind.method_def?.should be_true
    def_node.text.should eq "def foo\n  1 + 2\nend"

    const_start = text0.byte_index("X = 42").not_nil!.to_u32
    const_end = (const_start + "X = 42".bytesize).to_u32
    const_node = store.node_at(0_u32, TextRange.new(const_start, const_end)).not_nil!
    const_node.kind.const_assign?.should be_true
    const_node.text.should eq "X = 42"

    # Non-matching or out-of-bounds range returns nil.
    store.node_at(0_u32, TextRange.new(def_start, def_end + 2_u32)).should be_nil
    store.node_at(0_u32, TextRange.new(0_u32, 9999_u32)).should be_nil
    store.node_at(99_u32, TextRange.new(0_u32, 1_u32)).should be_nil
  end

  it "evicts least-recently-used trees and supports drop_tree" do
    store = ExpansionStore.new(max_trees: 2)
    f = FileId.new(0_u32)
    sm = Macros::SpanMap.new(f, TextRange.new(0_u32, 1_u32))
    3.times do |i|
      store.add(f, TextRange.new(0_u32, 1_u32), "m#{i}", store_site(f), "def f#{i}; #{i}; end", sm)
    end

    t0 = store.tree_for(0_u32).not_nil!
    t1 = store.tree_for(1_u32).not_nil!
    store.cached_tree_count.should eq 2

    # Promote id 0 so id 1 becomes least recently used.
    store.tree_for(0_u32).should be t0
    store.tree_for(2_u32).not_nil!

    store.cached_tree_count.should eq 2
    store.tree_cached?(0_u32).should be_true
    store.tree_cached?(1_u32).should be_false
    store.tree_cached?(2_u32).should be_true

    # Dropping id 0 removes it and causes a fresh parse on next access.
    store.drop_tree(0_u32)
    store.tree_cached?(0_u32).should be_false
    t0_again = store.tree_for(0_u32).not_nil!
    t0_again.same?(t0).should be_false
    t1.should_not be_nil
  end
end
