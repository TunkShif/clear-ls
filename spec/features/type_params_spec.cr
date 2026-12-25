require "../support/feature_client"
require "../support/prelude"

private SRC = <<-CR
  class Key; end

  class Box(T)
    @value : T

    def initialize(@value : T)
    end

    def get : T
      @value
    end

    def map(& : T -> U) : Box(U) forall U
      Box(U).new(yield @value)
    end

    def self.empty_of : T.class
      T
    end

    def shadow(x : T) : T forall T
      x
    end

    class Inner
      def t : T
      end
    end
  end

  class Box
    def again : T
      @value
    end
  end

  def first_of(xs : Array(E)) : E forall E
    xs.first
  end

  struct Pair(K, *V)
    def initialize(@k : K, *@v : *V)
    end
  end

  class Store(Key)
    def get(k : Key) : Key
      k
    end
  end

  b = Box(Int32).new(1)
  k = Key.new
  CR

private def at(c, needle, shift = 0, nth = 0)
  text = File.read(File.join(c.root, "src/a.cr"))
  off = -1
  (nth + 1).times { off = text.index!(needle, off + 1) }
  off += shift
  before = text[0, off]
  {line: before.count('\n'), character: off - (before.rindex('\n').try(&.+(1)) || 0)}
end

# "line:col" (1-based line) of the *nth* occurrence of *needle* + *shift*.
private def lc(c, needle, shift = 0, nth = 0) : String
  p = at(c, needle, shift, nth)
  "#{p[:line] + 1}:#{p[:character]}"
end

private def def_of(c, u, pos) : Array(String)
  c.locations_at("textDocument/definition", u, pos).map { |l| "#{l.line}:#{l.character}" }
end

describe "type parameters" do
  it "jumps to the declaring token and names the role" do
    with_client({"src/a.cr" => SRC}, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      t_decl = [lc(c, "class Box(T)", 10)]
      {
        {"class Box(T)", 10}            => t_decl,
        {"@value : T", 9}               => t_decl,
        {"@value : T)", 9}              => t_decl,
        {"get : T", 6}                  => t_decl,
        {"& : T ->", 4}                 => t_decl,
        {"T.class", 0}                  => t_decl,
        {"T\n  end\n\n  def shadow", 0} => t_decl,
        {"Array(E)", 6}                 => [lc(c, "forall E", 7)],
        {") : E forall", 4}             => [lc(c, "forall E", 7)],
        {"Pair(K, *V)", 9}              => [lc(c, "Pair(K, *V)", 9)],
        {"*@v : *V", 7}                 => [lc(c, "Pair(K, *V)", 9)],
        {"(@k : K", 6}                  => [lc(c, "Pair(K, *V)", 5)],
        {"again : T", 8}                => t_decl, # reopening without params
      }.each do |(needle, shift), expected|
        def_of(c, u, at(c, needle, shift)).should eq(expected), "definition at #{needle.inspect}"
      end
      # `forall U` and `U` in `T -> U`, `Box(U)`, `Box(U).new`.
      u_decl = [lc(c, "forall U", 7)]
      def_of(c, u, at(c, "T -> U", 5)).should eq u_decl
      def_of(c, u, at(c, ": Box(U)", 6)).should eq u_decl
      def_of(c, u, at(c, "Box(U).new", 4)).should eq u_decl
      c.hover_at(u, at(c, "@value : T", 9)).not_nil!.should contain "type parameter of `Box(T)`"
      c.hover_at(u, at(c, "Pair(K, *V)", 9)).not_nil!.should contain "type parameter of `Pair(K, *V)`"
      c.hover_at(u, at(c, "T -> U", 5)).not_nil!.should contain "free variable of `map` (`forall U`)"
      c.hover_at(u, at(c, "again : T", 8)).not_nil!.should contain "type parameter of `Box(T)`"
    end
  end

  it "follows the compiler's scoping" do
    with_client({"src/a.cr" => SRC}, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      # `forall T` shadows the type param.
      def_of(c, u, at(c, "shadow(x : T)", 11)).should eq [lc(c, "forall T", 7)]
      # A nested type doesn't see the outer param.
      c.hover_at(u, at(c, "def t : T", 8)).to_s.should_not contain "type parameter"
      # A param shadows a constant of the same name.
      def_of(c, u, at(c, "get(k : Key)", 8)).should eq [lc(c, "Store(Key)", 6)]
      c.hover_at(u, at(c, "get(k : Key)", 8)).not_nil!.should contain "type parameter of `Store(Key)`"
      # Outside, `Key` is still the class.
      def_of(c, u, at(c, "Key.new", 0)).should eq [lc(c, "class Key", 6)]
      # The class name in a header is not a param.
      def_of(c, u, at(c, "class Box(T)", 6)).size.should eq 2
    end
  end

  it "highlights uses in scope and marks them as type parameters" do
    with_client({"src/a.cr" => SRC}, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      hl = c.request("textDocument/documentHighlight", {textDocument: {uri: u}, position: at(c, "get : T", 6)}).as_a
      got = hl.map { |h| "#{h["range"]["start"]["line"].as_i + 1}:#{h["range"]["start"]["character"].as_i}" }
      got.should contain lc(c, "class Box(T)", 10)
      got.should contain lc(c, "get : T", 6)
      got.should contain lc(c, "& : T", 4)
      got.should contain lc(c, "T.class")
      got.should_not contain lc(c, "shadow(x : T)", 11) # `forall T`: another T
      got.should_not contain lc(c, "def t : T", 8)      # Inner doesn't see it
      tok = c.request("textDocument/semanticTokens/full", {textDocument: {uri: u}})["data"].as_a.map(&.as_i)
      types = IDE::TokenType.names
      text = File.read(File.join(c.root, "src/a.cr")).lines
      line = col = 0
      found = [] of String
      tok.each_slice(5) do |(dl, dc, len, ty, _)|
        line += dl
        col = dl == 0 ? col + dc : dc
        found << "#{line + 1}:#{text[line][col, len]}:#{types[ty]}" if text[line][col, len]?.in?("T", "U", "Key")
      end
      ln = ->(needle : String) { at(c, needle)[:line] + 1 }
      found.should contain "#{ln.call("@value : T")}:T:TypeParameter"
      found.should contain "#{ln.call("forall U")}:U:TypeParameter"
      found.should contain "#{ln.call("def get(k : Key)")}:Key:TypeParameter"
      found.should contain "#{ln.call("class Key")}:Key:Class"
    end
  end
end

private def tp_refs(c : FeatureClient, file : String, pos, include_declaration = true) : Array(String)
  c.locations_at("textDocument/references", c.uri(file), pos, include_declaration: include_declaration).map do |l|
    "#{File.basename(l.path)}:#{l.line}:#{l.character}"
  end
end

private def tp_rename_edits(c : FeatureClient, file : String, pos, new_name : String) : Array(String)
  u = c.open(file)
  r = c.request("textDocument/rename", {textDocument: {uri: u}, position: pos, newName: new_name})
  edits = [] of String
  r["changes"].as_h.each do |uri, list|
    name = File.basename(VFS.path_for(uri).not_nil!)
    list.as_a.each do |e|
      s, en = e["range"]["start"], e["range"]["end"]
      edits << "#{name}:#{s["line"].as_i + 1}:#{s["character"].as_i}-#{en["character"].as_i}=#{e["newText"].as_s}"
    end
  end
  edits.sort
end

private def tp_rename_error(c : FeatureClient, file : String, pos, new_name : String) : String
  u = c.open(file)
  c.request("textDocument/rename", {textDocument: {uri: u}, position: pos, newName: new_name})
  ""
rescue ex
  ex.message || ""
end

describe "type parameters and references" do
  it "doesn't count a shadowing param as a use of the class" do
    with_client({"src/a.cr" => "class Key; end\n\nclass Store(Key)\n  def get(k : Key) : Key\n    k\n  end\nend\n\nk = Key.new\n"}, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      refs = c.request("textDocument/references", {textDocument: {uri: u}, position: {line: 0, character: 6}, context: {includeDeclaration: true}}).as_a
      refs.map { |r| r["range"]["start"]["line"].as_i + 1 }.sort.should eq [1, 9]
    end
  end

  it "finds references of type parameters and forall variables in one file" do
    with_client({"src/a.cr" => SRC}, PRELUDE_FILES) do |c|
      c.open("src/a.cr")
      expected_with_decl = [
        "a.cr:#{lc(c, "class Box(T)", 10)}",
        "a.cr:#{lc(c, "@value : T", 9)}",
        "a.cr:#{lc(c, "@value : T)", 9)}",
        "a.cr:#{lc(c, "get : T", 6)}",
        "a.cr:#{lc(c, "& : T ->", 4)}",
        "a.cr:#{lc(c, "T.class")}",
        "a.cr:#{lc(c, "T\n  end\n\n  def shadow", 0)}",
        "a.cr:#{lc(c, "again : T", 8)}",
      ].sort
      # From declaration and from use.
      tp_refs(c, "src/a.cr", at(c, "class Box(T)", 10)).sort.should eq expected_with_decl
      tp_refs(c, "src/a.cr", at(c, "get : T", 6)).sort.should eq expected_with_decl
      # Excluding declaration drops the header token only.
      expected_no_decl = expected_with_decl.reject("a.cr:#{lc(c, "class Box(T)", 10)}")
      tp_refs(c, "src/a.cr", at(c, "get : T", 6), include_declaration: false).sort.should eq expected_no_decl

      # `forall U` stays within its method.
      u_with_decl = [
        "a.cr:#{lc(c, "T -> U", 5)}",
        "a.cr:#{lc(c, ": Box(U)", 6)}",
        "a.cr:#{lc(c, "forall U", 7)}",
        "a.cr:#{lc(c, "Box(U).new", 4)}",
      ].sort
      tp_refs(c, "src/a.cr", at(c, "forall U", 7)).sort.should eq u_with_decl
      tp_refs(c, "src/a.cr", at(c, "T -> U", 5), include_declaration: false).sort.should eq(
        u_with_decl.reject("a.cr:#{lc(c, "forall U", 7)}")
      )

      # Shadowed `forall T` only sees its own def.
      t_shadow = [
        "a.cr:#{lc(c, "shadow(x : T)", 11)}",
        "a.cr:#{lc(c, ") : T forall T", 4)}",
        "a.cr:#{lc(c, "forall T", 7)}",
      ].sort
      tp_refs(c, "src/a.cr", at(c, "shadow(x : T)", 11)).sort.should eq t_shadow
    end
  end

  it "highlights multiple reopenings with parameter headers together" do
    src = <<-CR
      class Box(T)
        def a : T
        end
      end

      class Box(T)
        def b : T
        end
      end
      CR
    with_client({"src/a.cr" => src}, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      hl = c.request("textDocument/documentHighlight", {textDocument: {uri: u}, position: {line: 1, character: 10}}).as_a
      got = hl.map { |h| "#{h["range"]["start"]["line"].as_i + 1}:#{h["range"]["start"]["character"].as_i}" }.sort
      got.should eq ["1:10", "2:10", "6:10", "7:10"]
    end
  end

  it "finds references and renames type parameters across reopenings and files" do
    files = {
      "shard.yml" => "name: app\ntargets:\n  app:\n    main: src/a.cr\n",
      "src/a.cr"  => "require \"./b\"\nrequire \"./c\"\nrequire \"./d\"\n\nmodule Outer\n  class Box(T)\n    def a : T\n      @v\n    end\n  end\nend\n",
      "src/b.cr"  => "class Outer::Box(T)\n  @v : T\n  def initialize(@v : T)\n  end\nend\n",
      "src/c.cr"  => "module Outer\n  class Box\n    def c(x : T) : T\n      x\n    end\n  end\nend\n",
      "src/d.cr"  => "def Outer::Box.make(x : T) : T\n  x\nend\n",
    }
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/a.cr")
      refs = tp_refs(c, "src/a.cr", c.pos("src/a.cr", "class Box(T)", 10)).sort
      refs.should eq [
        "a.cr:6:12",
        "a.cr:7:12",
        "b.cr:1:17",
        "b.cr:2:7",
        "b.cr:3:22",
        "c.cr:3:14",
        "c.cr:3:19",
        "d.cr:1:24",
        "d.cr:1:29",
      ]
      refs_no_decl = tp_refs(c, "src/c.cr", c.pos("src/c.cr", "x : T", 4), include_declaration: false).sort
      refs_no_decl.should eq [
        "a.cr:7:12",
        "b.cr:2:7",
        "b.cr:3:22",
        "c.cr:3:14",
        "c.cr:3:19",
        "d.cr:1:24",
        "d.cr:1:29",
      ]

      prep = c.request("textDocument/prepareRename", {textDocument: {uri: c.open("src/c.cr")}, position: c.pos("src/c.cr", "x : T", 4)})
      prep["placeholder"].should eq "T"

      edits = tp_rename_edits(c, "src/a.cr", c.pos("src/a.cr", "class Box(T)", 10), "Elem")
      edits.should eq [
        "a.cr:6:12-13=Elem",
        "a.cr:7:12-13=Elem",
        "b.cr:1:17-18=Elem",
        "b.cr:2:7-8=Elem",
        "b.cr:3:22-23=Elem",
        "c.cr:3:14-15=Elem",
        "c.cr:3:19-20=Elem",
        "d.cr:1:24-25=Elem",
        "d.cr:1:29-30=Elem",
      ]
    end
  end

  it "renames splat type parameters and forall variables" do
    with_client({"src/a.cr" => SRC}, PRELUDE_FILES) do |c|
      edit_at = ->(needle : String, shift : Int32, len : Int32, text : String) do
        p = at(c, needle, shift)
        "a.cr:#{p[:line] + 1}:#{p[:character]}-#{p[:character] + len}=#{text}"
      end

      v_edits = tp_rename_edits(c, "src/a.cr", at(c, "*@v : *V", 7), "Rest")
      v_edits.should eq [
        edit_at.call("Pair(K, *V)", 9, 1, "Rest"),
        edit_at.call("*@v : *V", 7, 1, "Rest"),
      ].sort

      u_edits = tp_rename_edits(c, "src/a.cr", at(c, "forall U", 7), "Out")
      u_edits.should eq [
        edit_at.call("T -> U", 5, 1, "Out"),
        edit_at.call(": Box(U)", 6, 1, "Out"),
        edit_at.call("forall U", 7, 1, "Out"),
        edit_at.call("Box(U).new", 4, 1, "Out"),
      ].sort
    end
  end

  it "refuses invalid, colliding, or library type parameter renames" do
    files = {
      "src/a.cr" => <<-CR,
        class Box(T)
          def label : String
            "x"
          end

          def map(x : T) : U forall U
            x
          end

          def free_use(x : T) : U forall U
            x
          end
        end

        struct Pair(K, *V)
        end

        class Array(T)
          def extra_item : T
            first
          end
        end

        xs = [] of Int32
        CR
    }
    with_client(files, PRELUDE_FILES) do |c|
      # Invalid name
      tp_rename_error(c, "src/a.cr", c.pos("src/a.cr", "class Box(T)", 10), "elem").should contain "not a valid type parameter name"
      # Duplicate type param
      tp_rename_error(c, "src/a.cr", c.pos("src/a.cr", "Pair(K, *V)", 5), "V").should contain "already has a type parameter"
      # Shadowed by forall U
      tp_rename_error(c, "src/a.cr", c.pos("src/a.cr", "class Box(T)", 10), "U").should contain "forall U"
      # Referenced constant String in Box
      tp_rename_error(c, "src/a.cr", c.pos("src/a.cr", "class Box(T)", 10), "String").should contain "already used"
      # Free variable colliding with referenced T in method
      tp_rename_error(c, "src/a.cr", c.pos("src/a.cr", "forall U", 7), "T").should contain "already referenced"
      # Reopened stdlib type parameter in workspace
      tp_rename_error(c, "src/a.cr", c.pos("src/a.cr", "class Array(T)", 12), "Elem").should contain "outside the workspace"
      # Stdlib / library type parameter directly in stdlib file
      std = File.join(c.root, ".stdlib", "enumerable.cr")
      u = VFS.uri_for(std)
      c.notify("textDocument/didOpen", {textDocument: {uri: u, languageId: "crystal", version: 1, text: File.read(std)}})
      err = begin
        c.request("textDocument/prepareRename", {textDocument: {uri: u}, position: c.pos(".stdlib/enumerable.cr", "module Enumerable(T)", 18)})
        ""
      rescue ex
        ex.message || ""
      end
      err.should contain "outside the workspace"
    end
  end
end

# Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).
describe "phantom generic units, metatype overloads, and forall block results" do
  it "hovers phantom generic structs and T.class metatype overloads" do
    files = {
      "src/a.cr" => <<-CR,
        module Dim
          struct Meters; end
          struct Seconds; end
          struct Rate; end
        end

        struct Measure(U)
          getter raw : Float64

          def initialize(@raw : Float64)
          end

          def +(other : Measure(U)) : Measure(U)
            Measure(U).new(@raw + other.raw)
          end
        end

        def rate_of(dist : Measure(Dim::Meters), span : Measure(Dim::Seconds)) : Measure(Dim::Rate)
          Measure(Dim::Rate).new(dist.raw)
        end

        def default_zero(kind : Int32.class) : Int32
          0
        end

        def default_zero(kind : String.class) : String
          ""
        end

        def use_phantom
          d = Measure(Dim::Meters).new(10.0) + Measure(Dim::Meters).new(5.0)
          r = rate_of(d, Measure(Dim::Seconds).new(3.0))
          zi = default_zero(Int32)
          zs = default_zero(String)
          {d, r, zi, zs}
        end
        CR
    }
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/a.cr")
      c.hover!("src/a.cr", "d = Measure").should contain("d : Measure(Dim::Meters)")
      c.hover!("src/a.cr", "r = rate_of").should contain("r : Measure(Dim::Rate)")
      c.hover!("src/a.cr", "zi = default_zero").should contain("zi : Int32")
      c.hover!("src/a.cr", "zs = default_zero").should contain("zs : String")
    end
  end

  it "hovers Outcome(T, E)#map with forall U block return type" do
    files = {
      "src/a.cr" => <<-CR,
        struct Outcome(T, E)
          def self.ok(val : T) : self
            new
          end

          def map(& : T -> U) : Outcome(U, E) forall U
            Outcome(U, E).new
          end

          def unwrap_or(fallback : T) : T
            fallback
          end
        end

        def use_outcome
          raw = Outcome(Int32, String).ok(42)
          mapped = raw.map { |n| "ok" }
          val = mapped.unwrap_or("err")
          {mapped, val}
        end
        CR
    }
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/a.cr")
      c.hover!("src/a.cr", "mapped = raw.map").should contain("mapped : Outcome(String, String)")
      c.hover!("src/a.cr", "val = mapped.unwrap_or").should contain("val : String")
    end
  end
end
