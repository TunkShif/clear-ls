require "../spec_helper"

include ClearLS

require "../support/feature_client"
require "../support/prelude"

# A call resolving only to macros is typed by expanding it and typing
# the expansion in the caller's scope (issue #25, stage 2).
MACRO_VALUE = <<-CR
  macro twice(e)
    {{e}} + {{e}}
  end

  n = twice(1)
  s = twice("a").
  CR

describe "value macro calls" do
  it "hovers the expanded type and completes on it" do
    with_client({"src/app.cr" => MACRO_VALUE}, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "n =").not_nil!.should contain("n : Int32")
      pos = c.pos("src/app.cr", "twice(\"a\").", "twice(\"a\").".size)
      labels = c.completion_items("src/app.cr", pos).map(&.["label"].as_s)
      labels.should contain("upcase")
      labels.should contain("size")
    end
  end
end
