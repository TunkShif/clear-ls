require "../support/feature_client"
require "../support/prelude"

# A def whose body yields accepts a block without declaring `&block`
# (issue #20).
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    class MutableImage
      def draw_line : Nil
      end
    end

    class Image
      # Yields without `&block`, like Vips::Image#mutate.
      def mutate : MutableImage
        img = MutableImage.new
        yield img
        img
      end

      # The same, with the block declared.
      def mutate_declared(&) : MutableImage
        img = MutableImage.new
        yield img
        img
      end

      # The declared return type is used even without `&block`.
      def mutate_annotated : MutableImage
        img = MutableImage.new
        yield img
        img
      end
    end

    img = Image.new
    a = img.mutate { |x| x.draw_line }
    b = img.mutate_declared { |y| y.draw_line }
    c = img.mutate_annotated { |z| z.draw_line }
    CR
}

describe "defs that yield without declaring `&block`" do
  it "binds the call and types the result and block args" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "a = ").should contain "a : MutableImage\n"
      c.hover!("src/app.cr", "b = ").should contain "b : MutableImage\n"
      c.hover!("src/app.cr", "c = ").should contain "c : MutableImage\n"
      c.hover!("src/app.cr", "x.draw_line").should contain "x : MutableImage\n"
      c.hover!("src/app.cr", "y.draw_line").should contain "y : MutableImage\n"
      c.hover!("src/app.cr", "z.draw_line").should contain "z : MutableImage\n"
    end
  end

  it "completes on the block arg and resolves calls inside the block" do
    with_client(APP, PRELUDE_FILES) do |c|
      items = c.completion_items("src/app.cr", c.pos("src/app.cr", "x.draw_line", 2))
      items.map(&.["label"].as_s).should contain "draw_line"
      defs = c.locations("textDocument/definition", "src/app.cr", "x.draw_line", 3)
      defs.map { |l| {l.line, l.character} }.should eq [{2, 6}] # MutableImage#draw_line
    end
  end

  it "shows an inlay hint on the block arg" do
    with_client(APP, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 40, character: 0}}})
      got = hints.as_a.map { |h| {h["position"]["line"].as_i, h["position"]["character"].as_i, h["label"].as_s} }
      x = c.pos("src/app.cr", "|x|", 2)
      got.should contain({x[:line], x[:character], ": MutableImage"}) # block arg `x`
    end
  end

  it "ignores yield in comments/strings and supports multiline with-yield" do
    # Issue #51: CST-backed `yields?` and `with_yield_def?` checks.
    app = {
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => <<-CR,
        class Builder
          def make_num : Int32
            42
          end
        end

        class Host
          def pick : Int32
            # does not yield
            s = "yield"
            1
          end

          def pick(&block) : String
            yield
            "ok"
          end

          def run_with(&)
            b = Builder.new
            with b \\
              yield
          end
        end

        def store(&cb : -> Nil)
          # does not yield; captures cb
          cb
        end

        host = Host.new
        picked = host.pick { }

        v : Int32? = 1
        store { v = nil }
        if v
          inside_if = v
        end

        host.run_with do
          built = make_num
        end
        CR
    }
    with_client(app, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover!("src/app.cr", "picked = ").should contain "picked : String\n"
      # `store` captures its block (does not yield despite its comment), so
      # captured `v` is not narrowed by `if v`.
      c.hover!("src/app.cr", "inside_if = ").should contain "inside_if : Int32?\n"
      c.hover!("src/app.cr", "built = ").should contain "built : Int32\n"
    end
  end
end
