require "./spec_helper"

include ClearLS

private def lc(l, c)
  LineCol.new(l.to_u32, c.to_u32)
end

private def with_tmp(& : String ->)
  dir = File.tempname("clear-ls-vfs")
  Dir.mkdir_p(dir)
  yield dir
ensure
  FileUtils.rm_rf(dir) if dir
end

require "file_utils"

describe VFS do
  it "interns normalised URIs to stable ids" do
    vfs = VFS.new
    a = vfs.id_for("file:///tmp/x/../a.cr")
    vfs.id_for("file:///tmp/a.cr").should eq a
    vfs.id_for("file:///tmp/b.cr").should_not eq a
    vfs.uri(a).should eq "file:///tmp/a.cr"
  end

  it "decodes and re-encodes percent-escaped paths" do
    VFS.normalize_uri("file:///tmp/my%20dir/a.cr").should eq "file:///tmp/my%20dir/a.cr"
    VFS.path_for("file:///tmp/my%20dir/a.cr").should eq "/tmp/my dir/a.cr"
    VFS.normalize_uri("untitled:Untitled-1").should eq "untitled:Untitled-1"
  end

  it "applies incremental changes in order" do
    vfs = VFS.new
    vfs.open("file:///a.cr", "a = 1\n", 1)
    state = vfs.change("file:///a.cr", 2, [
      {lc(0, 5), lc(0, 5), "\nb = 😀"},
      # Second edit is relative to the text after the first one.
      {lc(1, 4), lc(1, 6), "2"},
    ], PositionEncoding::UTF16)
    state.text.should eq "a = 1\nb = 2\n"
    state.version.should eq 2
    state.tree.root.sexp.should eq Syntax::Parser.new.parse(state.text).root.sexp
  end

  it "handles full-text replacement in a change batch" do
    vfs = VFS.new
    vfs.open("file:///a.cr", "x", 1)
    state = vfs.change("file:///a.cr", 2, [
      {lc(0, 0), lc(0, 1), "y"},
      {nil, nil, "z = 1"},
      {lc(0, 0), lc(0, 1), "w"},
    ], PositionEncoding::UTF16)
    state.text.should eq "w = 1"
  end

  it "keeps snapshots immutable across edits" do
    vfs = VFS.new
    vfs.open("file:///a.cr", "one", 1)
    snap = vfs.snapshot
    vfs.snapshot.should be(snap)
    vfs.change("file:///a.cr", 2, [{nil, nil, "two"}], PositionEncoding::UTF16)
    snap.file?("file:///a.cr").not_nil!.text.should eq "one"
    vfs.snapshot.file?("file:///a.cr").not_nil!.text.should eq "two"
    vfs.snapshot.generation.should be > snap.generation
  end

  it "prefers overlays over disk and falls back on close" do
    with_tmp do |dir|
      path = File.join(dir, "a.cr")
      File.write(path, "disk")
      uri = VFS.uri_for(path)
      vfs = VFS.new

      vfs.load(uri).not_nil!.text.should eq "disk"
      vfs.open(uri, "buffer", 1)
      vfs.file?(uri).not_nil!.text.should eq "buffer"

      File.write(path, "disk2")
      vfs.disk_changed(uri)
      vfs.file?(uri).not_nil!.text.should eq "buffer"

      vfs.close(uri)
      vfs.open?(uri).should be_false
      vfs.file?(uri).not_nil!.text.should eq "disk2"
    end
  end

  it "forgets closed buffers that have no disk file" do
    vfs = VFS.new
    vfs.open("untitled:1", "x", 1)
    vfs.close("untitled:1")
    vfs.file?("untitled:1").should be_nil
  end

  it "bumps revision on every content change" do
    vfs = VFS.new
    r1 = vfs.open("file:///a.cr", "a", 1).revision
    r2 = vfs.change("file:///a.cr", 2, [{nil, nil, "b"}], PositionEncoding::UTF16).revision
    r2.should be > r1
  end

  it "keeps pathless and relative file URIs as sent" do
    VFS.normalize_uri("file://").should eq "file://"
    VFS.path_for("file://").should be_nil
    VFS.normalize_uri("file:relative.cr").should eq "file:relative.cr"
    VFS.path_for("file:relative.cr").should be_nil
    VFS.normalize_uri("file:///").should eq "file:///"
    VFS.path_for("file:///").should eq "/"
    VFS.normalize_uri("file:///.").should eq "file:///"
  end

  it "answers an open document under the client's spelling" do
    vfs = VFS.new
    vfs.remember_client_uri("file:///tmp//x.cr")
    state = vfs.open("file:///tmp/x.cr", "x", 1)
    vfs.client_uri(state.id).should eq "file:///tmp//x.cr"
    vfs.client_uri("file:///tmp/x.cr").should eq "file:///tmp//x.cr"
    vfs.close("file:///tmp/x.cr")
    vfs.client_uri(state.id).should eq "file:///tmp/x.cr"
    vfs.client_uri("file:///tmp/x.cr").should eq "file:///tmp/x.cr"
  end

  it "bounds disk-loaded files with an LRU while keeping open overlays and stable revisions" do
    with_tmp do |dir|
      p1 = File.join(dir, "a.cr")
      p2 = File.join(dir, "b.cr")
      p3 = File.join(dir, "c.cr")
      File.write(p1, "a = 1\n")
      File.write(p2, "b = 2\n")
      File.write(p3, "c = 3\n")
      u1, u2, u3 = VFS.uri_for(p1), VFS.uri_for(p2), VFS.uri_for(p3)

      vfs = VFS.new(max_disk: 2)
      open_state = vfs.open("file:///open.cr", "open = 1\n", 1)
      s1 = vfs.load(u1).not_nil!
      s2 = vfs.load(u2).not_nil!
      # Touch u1 so u2 is least recently used.
      vfs.load(u1).not_nil!.revision.should eq s1.revision
      vfs.load(u3).not_nil!

      vfs.file?("file:///open.cr").should be(open_state)
      vfs.file?(u1).should_not be_nil
      vfs.file?(u3).should_not be_nil
      vfs.file?(u2).should be_nil
      vfs.memory_stats[:disk_cache].should eq 2

      # Reloading evicted unchanged file keeps its revision (and revision_of stays stable).
      vfs.revision_of(s2.id).should eq s2.revision
      s2_again = vfs.load(u2).not_nil!
      s2_again.revision.should eq s2.revision

      # read_transient reuses the stable revision without pinning in @disk.
      s1_trans = vfs.read_transient(u1).not_nil!
      s1_trans.revision.should eq s1.revision
      vfs.file?(u1).should be_nil

      # disk_changed invalidates the stable revision.
      File.write(p2, "b = 20\n")
      vfs.disk_changed(u2)
      vfs.load(u2).not_nil!.revision.should be > s2.revision
    end
  end
end
