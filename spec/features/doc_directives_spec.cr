require "../support/feature_client"
require "../support/prelude"

# Phase 22 step 5: doc directives as `crystal docs` resolves them.
private APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    class Base
      # Draws the shape.
      def draw(x)
      end

      # Base size.
      def size(a)
      end
    end

    class Shape < Base
      # Fits *a*.
      def fit(a : Int32)
      end

      # :ditto:
      def fit(a : String)
      end

      # :ditto:
      #
      # Also takes nil.
      def fit(a : Nil)
      end

      def plain
      end

      # :ditto:
      def after_plain
      end

      def draw(x)
      end

      # Own size.
      #
      # :inherit:
      def size(a)
      end

      # :nodoc:
      def internal
      end

      # :showdoc:
      # Shown anyway.
      def shown
      end
    end

    # :nodoc:
    module Hidden
    end

    s = Shape.new
    s.fit(1)
    s.fit("x")
    s.fit(nil)
    s.after_plain
    s.draw(1)
    s.size(1)
    s.internal
    s.shown
    Hidden
    CR
}

# The doc after the code block and the `→ T` line of a call hover.
private def doc_part(md : String) : String
  (md.split("```\n\n", 2)[1]? || "").sub(/\A→ `[^`]*`( \(inferred\))?(\n\n)?/, "")
end

describe "doc directives" do
  it "resolves :ditto:, :inherit:, :nodoc:, :showdoc: and copies a missing doc" do
    with_client(APP, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      doc_part(c.hover!("src/app.cr", "fit(1)")).should eq "Fits *a*."
      doc_part(c.hover!("src/app.cr", "fit(\"x\")")).should eq "Fits *a*."
      doc_part(c.hover!("src/app.cr", "fit(nil)")).should eq "Fits *a*.\n\nAlso takes nil."
      # The previous declaration has no doc: `:ditto:` gives none.
      c.hover!("src/app.cr", "after_plain\n").should_not contain ":ditto:"
      doc_part(c.hover!("src/app.cr", "after_plain\n")).should eq ""
      doc_part(c.hover!("src/app.cr", "draw(1)")).should eq "Draws the shape.\n\n_Description copied from `Base`_"
      doc_part(c.hover!("src/app.cr", "size(1)")).should eq "Own size.\n\nBase size."
      doc_part(c.hover!("src/app.cr", "internal\n")).should eq ""
      doc_part(c.hover!("src/app.cr", "shown\n")).should eq "Shown anyway."
      c.hover!("src/app.cr", "Hidden\n").should eq "```crystal\nmodule Hidden\n```"
    end
  end

  it "shows the ditto'd doc of the stdlib's second sprintf", tags: "slow" do
    files = {"shard.yml" => APP["shard.yml"], "src/app.cr" => "sprintf \"%s\", \"hi\"\nsprintf \"%s\", [\"hi\"]\n"}
    c = FeatureClient.new(files, real_stdlib: true)
    begin
      c.open("src/app.cr")
      second = c.hover!("src/app.cr", "sprintf \"%s\", [")
      second.should contain "args : Array | Tuple"
      second.should_not contain ":ditto:"
      doc_part(second).should eq doc_part(c.hover!("src/app.cr", "sprintf \"%s\", \"hi\""))
    ensure
      c.try(&.cleanup)
    end
  end
end
