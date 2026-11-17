require "../support/feature_client"
require "../support/prelude"

# Phase 22 step 1: a named argument matches an `@ivar` parameter by its
# name without `@` (the compiler's external name).
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    class P1(A)
      def initialize(@a : A, @flag = false)
      end
    end

    class Q
      def initialize(@flag = false, @@count = 0)
      end

      def flag
        @flag
      end

      def update(@flag = false, @@count = 0)
        self
      end
    end

    p = P1.new(1, flag: true)
    q = Q.new(flag: true, count: 3)
    f = Q.new(flag: true).flag
    u = Q.new.update(flag: true, count: 2)
    CR
}

describe "named arguments to @ivar params" do
  it "resolves the call: type, definition and signature help" do
    with_client(APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      c.hover!("src/app.cr", "p = ").should contain "p : P1(Int32)\n"
      c.hover!("src/app.cr", "q = ").should contain "q : Q\n"
      c.hover!("src/app.cr", "f = ").should contain "f : Bool\n"
      c.hover!("src/app.cr", "u = ").should contain "u : Q\n"
      c.locations("textDocument/definition", "src/app.cr", "update(flag").map(&.line).should eq [14]
      sig = c.request("textDocument/signatureHelp", {textDocument: {uri: u}, position: c.pos("src/app.cr", "2)")})
      sig["signatures"][0]["label"].as_s.should contain "@@count"
      sig["activeParameter"].as_i.should eq 1
    end
  end
end
