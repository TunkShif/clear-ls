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

# Stage 3: `@type`/path resolution (omarluq/di's `macro [](type)` shape).
DI_VALUE = <<-CR
  class Array(T)
    def self.new : Array(T)
      new
    end
    def first : T
    end
  end
  module Di
    macro [](type, name = nil)
      {% if type.is_a?(Generic) && type.name.resolve == Array %}
        {{type}}.new
      {% else %}
        {{type}}.new
      {% end %}
    end
  end
  class UserService
    def self.new : UserService
      new
    end
    def call : Int32
      1
    end
  end

  s = Di[UserService]
  a = Di[Array(UserService)].
  CR

describe "value macro calls" do
  it "completes and hovers through @type/paths (di shape)" do
    with_client({"src/app.cr" => DI_VALUE}, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "s =").not_nil!.should contain("s : UserService")
      pos = c.pos("src/app.cr", "Di[Array(UserService)].", "Di[Array(UserService)].".size)
      labels = c.completion_items("src/app.cr", pos).map(&.["label"].as_s)
      labels.should contain("first")
      labels.should_not contain("call")
    end
  end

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
