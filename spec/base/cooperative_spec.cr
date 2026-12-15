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

  it "stops aborting once disarmed" do
    Cooperative.arm(0.seconds, interval: 1) { false }
    Cooperative.disarm
    Cooperative.checkpoint # no raise
    Cooperative.relevant?.should be_false
  end
end
