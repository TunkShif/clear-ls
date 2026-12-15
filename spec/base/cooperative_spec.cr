require "../spec_helper"

include ClearLS

# `Cooperative` lets background work (warm-up) give the LSP thread back by
# aborting a body that outlives its slice. The abort must not leak state:
# the `Summaries` it was computing must be usable afterwards.
private def coop_site(name : String) : Semantics::Site
  item = Items::Item.new(
    Items::ItemKind::Def,
    name,
    TextRange.new(0_u32, 1_u32),
    TextRange.new(0_u32, 1_u32))
  Semantics::Site.new(FileId.new(0_u32), item)
end

private def coop_summaries : Types::Summaries
  Types::Summaries.new(Types::TypeTable.new(Semantics::DefMap.new))
end

describe ClearLS::Cooperative do
  it "raises from a checkpoint once the budget is spent" do
    Cooperative.arm(0.seconds, interval: 1) { false }
    expect_raises(Cooperative::Abort) { Cooperative.checkpoint }
  ensure
    Cooperative.disarm
  end

  it "holds the hook off until its interval" do
    Cooperative.arm(0.seconds, interval: 3) { false }
    2.times { Cooperative.checkpoint } # no raise
    expect_raises(Cooperative::Abort) { Cooperative.checkpoint }
  ensure
    Cooperative.disarm
  end

  it "aborts only the fiber that armed it" do
    Cooperative.arm(0.seconds, interval: 1) { false }
    raised = Channel(Bool).new
    spawn do
      Cooperative.checkpoint
      raised.send(false)
    rescue Cooperative::Abort
      raised.send(true)
    end
    raised.receive.should be_false
    # The arming fiber is still governed by the hook.
    expect_raises(Cooperative::Abort) { Cooperative.checkpoint }
  ensure
    Cooperative.disarm
  end

  it "leaves Summaries usable after an aborted summary" do
    summaries = coop_summaries
    site = coop_site("aborted")

    Cooperative.arm(0.seconds, interval: 1) { false }
    expect_raises(Cooperative::Abort) do
      summaries.get(site, Types::TyId.new(0), [] of Types::TyId) do
        Types::Summaries::Summary.new(Types::TyId.new(0), [] of Types::TyId)
      end
    end
    Cooperative.disarm

    # The stack unwound (`@stack` empty), so the same key computes rather
    # than answering Pending from a leaked frame.
    computed = 0
    result = summaries.get(site, Types::TyId.new(0), [] of Types::TyId) do
      computed += 1
      Types::Summaries::Summary.new(Types::TyId.new(1), [] of Types::TyId)
    end
    computed.should eq 1
    result.returns.should eq Types::TyId.new(1)
  end

  it "leaves Summaries clean after an abort mid-SCC" do
    table = Types::TypeTable.new(Semantics::DefMap.new)
    summaries = Types::Summaries.new(table)
    site_a = coop_site("scc_a")
    site_b = coop_site("scc_b")
    site_c = coop_site("scc_c")
    t1 = table.type_param("A")
    t2 = table.type_param("B")
    args = [t1]

    # Checkpoints: 1 entering a, 2 entering b, 3 recursive a inside b (cut -> b staged in @scc_members),
    # 4 entering c inside a -> triggers Cooperative::Abort mid-SCC.
    Cooperative.arm(0.seconds, interval: 4) { false }
    expect_raises(Cooperative::Abort) do
      summaries.get(site_a, t1, args) do |_|
        b_res = summaries.get(site_b, t1, args) do |_|
          summaries.get(site_a, t1, args) { Types::Summaries::Summary.new(t1, [] of Types::TyId) }
          Types::Summaries::Summary.new(t1, [] of Types::TyId)
        end
        summaries.get(site_c, t1, args) { Types::Summaries::Summary.new(t2, [] of Types::TyId) }
        b_res
      end
    end
    Cooperative.disarm

    summaries.size.should eq 0

    # No leaked @working/@scc_members entries: running the cycle again commits both a and b cleanly.
    res = summaries.get(site_a, t1, args) do |_|
      summaries.get(site_b, t1, args) do |_|
        a_cut = summaries.get(site_a, t1, args) { Types::Summaries::Summary.new(t1, [] of Types::TyId) }
        a_cut.returns == table.pending ? Types::Summaries::Summary.new(t1, [] of Types::TyId) : Types::Summaries::Summary.new(t2, [] of Types::TyId)
      end
    end
    res.returns.should eq t2
    summaries.size.should eq 2
  end

  it "stops aborting once disarmed" do
    Cooperative.arm(0.seconds, interval: 1) { false }
    Cooperative.disarm
    Cooperative.checkpoint # no raise
    Cooperative.relevant?.should be_false
  end
end
