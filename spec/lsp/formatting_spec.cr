require "../spec_helper"

include ClearLS
include ClearLS::LSP

private def hunks(old, new)
  Server.line_hunks(old, new).map { |h| {h.old_start, h.old_count, h.new_text} }
end

describe "Server.line_diff" do
  it "diffs whole lines" do
    Server.line_diff("a\nb\nc\n", "a\nb\nc\n").should be_nil
    r, t = Server.line_diff("a\n b\nc\n", "a\nb\nc\n").not_nil!
    {r.start, r.end, t}.should eq({2, 5, "b\n"})
    r, t = Server.line_diff("a\nb", "a\nb\n").not_nil!
    {r.start, r.end, t}.should eq({2, 3, "b\n"})
    r, t = Server.line_diff("x\n", "").not_nil!
    {r.start, r.end, t}.should eq({0, 2, ""})
  end
end

describe "Server.line_hunks" do
  it "splits a diff into hunks" do
    hunks("a\nb\nc\n", "a\nb\nc\n").should be_empty
    hunks("a\n b\nc\n d\ne\n", "a\nb\nc\nd\ne\n").should eq [{1, 1, "b\n"}, {3, 1, "d\n"}]
    hunks("a\nc\n", "a\nb\nc\n").should eq [{1, 0, "b\n"}]
    hunks("a\nb\nc\n", "a\nc\n").should eq [{1, 1, ""}]
    hunks("a\n b\n c\nd\n", "a\nb\nc\nd\n").should eq [{1, 2, "b\nc\n"}]
    hunks("x\n", "").should eq [{0, 1, ""}]
    hunks("", "x\n").should eq [{0, 0, "x\n"}]
  end

  it "reproduces the new text when every hunk is applied" do
    rng = Random.new(16)
    200.times do
      a = Array.new(rng.rand(0..12)) { %w(a b c d e).sample(rng) + "\n" }
      b = a.dup
      rng.rand(0..5).times do
        case rng.rand(3)
        when 0 then b.insert(rng.rand(0..b.size), %w(a b x y).sample(rng) + "\n")
        when 1 then b.delete_at(rng.rand(0...b.size)) unless b.empty?
        else        (b[rng.rand(0...b.size)] = "z\n") unless b.empty?
        end
      end
      old, new = a.join, b.join
      lines = a.dup
      Server.line_hunks(old, new).reverse_each do |h|
        lines[h.old_start, h.old_count] = h.new_text.lines(chomp: false)
      end
      lines.join.should eq new
    end
  end

  it "keeps the hunks touching the range" do
    old = "a\n b\nc\n d\ne\n"
    new = "a\nb\nc\nd\ne\n"
    Server.hunks_in_range(old, new, 1, 1).map(&.old_start).should eq [1]
    Server.hunks_in_range(old, new, 3, 4).map(&.old_start).should eq [3]
    Server.hunks_in_range(old, new, 0, 4).map(&.old_start).should eq [1, 3]
    Server.hunks_in_range(old, new, 2, 2).should be_empty
    # An insertion right after the selected line belongs to it.
    Server.hunks_in_range("a\nc\n", "a\nb\nc\n", 0, 0).size.should eq 1
    # Deletion then insertion: the second is kept with the first.
    Server.hunks_in_range("a\nx\nb\nc\n", "a\nb\ny\nc\n", 1, 1).map { |h| {h.old_start, h.old_count} }.should eq [{1, 1}, {3, 0}]
  end
end
