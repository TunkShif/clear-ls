require "../support/feature_client"
require "../support/prelude"

# Type display follows the compiler: `Tuple(...)`, `NamedTuple(...)`,
# `Proc(...)`.
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    def pick(c : Bool)
      c ? -> { 1 } : nil
    end

    tp = {1, "a"}
    nt = {A: 1, "b?": "x"}
    pr = -> { 1 }
    up = ->(x : Int32 | String) { x }
    np = pick(1 == 1)
    mc = {1, "a"}.class
    CR
}

describe "type display" do
  it "spells tuples, named tuples and procs like the compiler" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "tp = ").should contain "tp : Tuple(Int32, String)\n"
      c.hover!("src/app.cr", "nt = ").should contain "nt : NamedTuple(A: Int32, \"b?\": String)\n"
      c.hover!("src/app.cr", "pr = ").should contain "pr : Proc(Int32)\n"
      c.hover!("src/app.cr", "up = ").should contain "up : Proc((Int32 | String), (Int32 | String))\n"
      c.hover!("src/app.cr", "np = ").should contain "np : Proc(Int32)?\n"
      c.hover!("src/app.cr", "mc = ").should contain "mc : Tuple(Int32, String).class\n"
    end
  end
end
