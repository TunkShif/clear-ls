# Fixtures and helpers shared by more than one spec/features file.
require "./feature_client"
require "./prelude"

APP = {
  "shard.yml"          => "name: app\n",
  "src/app.cr"         => <<-CR,
    require "./models/*"
    require "dep"

    # The application.
    module App
      VERSION = "1.0"

      class Service < Dep::Base
        include Dep::Helpers

        def run(x : Models::User) : Nil
          Models::User::ROLE
        end
      end
    end
    CR
  "src/models/user.cr" => <<-CR,
    module App::Models
      # A user account.
      class User
        ROLE = :admin
        getter name : String

        def initialize(@name)
        end
      end
    end
    CR
  "lib/dep/src/dep.cr" => <<-CR,
    module Dep
      # Base class from a shard.
      abstract class Base
      end

      module Helpers
      end
    end
    CR
}

FEEDBACK_APP = {
  "src/fb.cr" => <<-CR,
    class Counter
      @count : Int32 = 0
      @@instances = 0
      getter label : String

      def initialize(@label : String)
      end

      # Builds a counter.
      def self.build(label : String) : Counter
        @@instances
        new(label)
      end

      def bump : Int32
        self.label
        @count
      end

      def self.make : Counter
        self.build("x")
      end

      self.make

      def +(other : Counter) : Int32
        0
      end
    end

    def run(c : Counter)
      x = 
    end
    CR
}

SNIPPET_CAPS = {completion: {completionItem: {snippetSupport: true, insertTextModeSupport: {valueSet: [1, 2]}}}}

# Completion items at the `‸` in *path*'s text (the marker is removed
# before the file is written).
def items_at(files : Hash(String, String), path : String, caps = SNIPPET_CAPS, settings = nil, real_stdlib = false) : Array(JSON::Any)
  marked = files[path]
  cur = marked.index!('‸')
  line = marked[0, cur].count('\n')
  col = cur - (marked.rindex('\n', cur - 1).try(&.+(1)) || 0)
  plain = files.transform_values(&.sub("‸", ""))
  c = FeatureClient.new(plain, text_document_caps: caps, real_stdlib: real_stdlib)
  begin
    c.notify("workspace/didChangeConfiguration", {settings: {clearLs: settings}}) if settings
    u = c.open(path)
    r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: line, character: col}})
    r["items"].as_a
  ensure
    c.cleanup
  end
end

C_STD = PRELUDE_FILES.merge({
  "lib_c.cr" => <<-CR,
    struct UInt32 < Int; end

    lib LibC
      alias Int = Int32
      alias UInt = UInt32
    end
    CR
  # `require "c/..."` resolves under lib_c/<arch>-<os> (the spec
  # project's target is x86_64-unknown-linux-gnu).
  "lib_c/x86_64-linux-gnu/c/stdint.cr" => <<-CR,
    lib LibC
      alias UInt32T = UInt
    end
    CR
  "lib_c/x86_64-linux-gnu/c/string.cr" => <<-CR,
    require "./stdint"

    lib LibC
      fun strlen(s : UInt8*) : UInt32T
    end
    CR
  "lib_c/aarch64-darwin/c/stdint.cr" => "lib LibC\n  alias UInt32T = UInt64\nend\n",
})

def ffi_hover(c : FeatureClient, needle : String, shift = 0) : String?
  u = c.uri("src/app.cr")
  r = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", needle, shift)})
  r.as_h?.try(&.["contents"]?).try(&.["value"].as_s)
end

LOCALS_APP = {
  "src/app.cr" => <<-CR,
    module App
      class Greeter
        def initialize(@name : String)
        end

        def greet(times = 1)
          message = "hi \#{@name}"
          times.times do |i|
            message += i.to_s
          end
          message
        end
      end
    end
    CR
}

TYPED_APP = {
  "src/app.cr" => <<-CR,
    module App
      # A person.
      class User
        getter name : String
        @age : Int32

        def initialize(@name : String, @age : Int32)
        end

        # Display string.
        def label(prefix : String) : String
          prefix + name
        end

        def self.build(name : String) : User
          new(name, 0)
        end
      end

      def self.run(users : Array(User))
        first = users.first
        names = users.map { |u| u.name }
        count = names.size
        maybe = first.name
        x = 
      end
    end
    CR
}

FLOW_APP = {
  "src/flow.cr" => <<-CR,
    def run(io : IO, c : Bool)
      x = 1
      x = "s"
      x.size
      line = io.gets
      if line
        line.size
      end
      line.size
      y = 1
      y = "t" if c
      case y
      when Int32
        y.abs
      when String
        y.upcase
      end
      z = 
    end
    CR
}

CALLS_APP = {
  "src/calls.cr" => <<-CR,
    def run(io : IO, value)
      a = io.gets(10)
      b = io.gets(value)
      c = io.gets("END", chomp: true)
    end
    CR
}

NAV_APP = {
  "src/nav.cr" => <<-CR,
    abstract class Shape
      abstract def area : Int32

      def describe : String
        area.to_s
      end
    end

    class Square < Shape
      def area : Int32
        4
      end
    end

    class Circle < Shape
      def area : Int32
        3
      end
    end

    class Big < Square
    end

    def run(s : Shape, io : IO)
      s.area
      s.describe
      io.gets(10)
    end
    CR
}

# Runs the installed compiler (~0.5 s per check).
COMPILER_ON = {enabled: true, debounceMs: 0}

REFS_APP = {
  "shard.yml"   => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr"  => <<-CR,
    require "./shapes"

    def area_of(s : Shape) : Int32
      s.area
    end

    sq = Square.new
    sq.area
    sq.name
    c = Circle.new
    c.area
    puts Square::SIDES
    CR
  "src/shapes.cr" => <<-CR,
    abstract class Shape
      abstract def area : Int32
    end

    class Square < Shape
      SIDES = 4

      def area : Int32
        SIDES * 2
      end

      def name : String
        "square"
      end
    end

    class Circle < Shape
      def area : Int32
        3
      end

      # Same name, unrelated type.
      def name : String
        "circle"
      end
    end

    class Square
      def describe(other)
        other.name
      end
    end
    CR
  # Unrelated program: its Square is not the project's.
  "scripts/other.cr" => "class Square\n  def area : Int32\n    1\n  end\nend\nSquare.new.area\n",
}

def hover_text_or_nil(c, path, needle, shift = 0) : String
  u = c.open(path)
  h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos(path, needle, shift)})
  h.raw.nil? ? "nil" : h["contents"]["value"].as_s
end
