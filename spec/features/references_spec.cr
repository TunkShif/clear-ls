require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

# `path:line:character` of every reference, declaration included.
private def refs_at(c : FeatureClient, path : String, needle : String, shift = 0) : Array(String)
  c.locations("textDocument/references", path, needle, shift, open: true, include_declaration: true).map { |l| "#{l.path}:#{l.line}:#{l.character}" }.sort
end

private def rename_at(c : FeatureClient, path : String, needle : String, shift, new_name : String) : Hash(String, String)
  u = c.open(path)
  edit = c.request("textDocument/rename", {textDocument: {uri: u}, position: c.pos(path, needle, shift), newName: new_name})
  result = {} of String => String
  edit["changes"].as_h.each do |uri, es|
    file = VFS.path_for(uri).not_nil!
    text = File.read(file)
    li = LineIndex.new(text)
    es.as_a.map { |e| {li.offset(LineCol.new(e["range"]["start"]["line"].as_i.to_u32, e["range"]["start"]["character"].as_i.to_u32), PositionEncoding::UTF16),
                       li.offset(LineCol.new(e["range"]["end"]["line"].as_i.to_u32, e["range"]["end"]["character"].as_i.to_u32), PositionEncoding::UTF16), e["newText"].as_s} }
      .sort_by { |(a, _, _)| -a.to_i }.each { |(a, b, t)| text = text.byte_slice(0, a) + t + text.byte_slice(b, text.bytesize - b) }
    result[file.lchop(c.root + "/")] = text
  end
  result
end

private def refs(c, path, needle, shift = 0, decl = true) : Array(String)
  c.locations("textDocument/references", path, needle, shift, open: true, include_declaration: decl).map { |l| "#{File.basename(l.path)}:#{l.line}:#{l.character}" }
end

IVAR_APP = {
  "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
  "src/app.cr" => <<-CR,
    class Item
      @count : Int32 = 0
      property name = "hello"

      def initialize(@price : Int32)
      end

      def touch
        @seen = true
      end

      def reset
        @seen = false
      end

      def say_my_name
        print @name, @count, @price, @seen
      end
    end

    class Special < Item
      def bump
        @count += 1
      end
    end

    class Other
      def initialize
        @count = 5
      end

      def get
        @count
      end
    end
    CR
}

private def defs_of(c, needle, shift) : Array(String)
  c.locations("textDocument/definition", "src/app.cr", needle, shift, open: true).map { |l| "#{l.line}:#{l.character}" }
end

private def rename_edits(c, path, needle, shift, new_name) : Array(String)
  u = c.open(path)
  r = c.request("textDocument/rename", {textDocument: {uri: u}, position: c.pos(path, needle, shift), newName: new_name})
  r["changes"].as_h.flat_map do |uri, edits|
    edits.as_a.map { |e| "#{uri.split("/").last}:#{e["range"]["start"]["line"].as_i + 1}:#{e["range"]["start"]["character"].as_i}-#{e["range"]["end"]["character"].as_i}=#{e["newText"]}" }
  end.sort
end

private def rename_error(c, path, needle, shift, new_name = "x") : String
  u = c.open(path)
  c.request("textDocument/rename", {textDocument: {uri: u}, position: c.pos(path, needle, shift), newName: new_name})
  "no error"
rescue ex
  ex.message.not_nil!
end

describe "references and rename of locals" do
  it "highlights reads and writes, and lists references" do
    with_client(LOCALS_APP) do |c|
      u = c.open("src/app.cr")
      hl = c.request("textDocument/documentHighlight", {textDocument: {uri: u}, position: c.pos("src/app.cr", "message =")})
      hl.as_a.map { |h| {h["range"]["start"]["line"].as_i, h["kind"].as_i} }.should eq [{6, 3}, {8, 2}, {8, 3}, {10, 2}]
      refs = c.request("textDocument/references", {textDocument: {uri: u}, position: c.pos("src/app.cr", "message ="), context: {includeDeclaration: false}})
      refs.as_a.map(&.["range"]["start"]["line"].as_i).should eq [8, 8, 10]
    end
  end

  it "renames locals" do
    with_client(LOCALS_APP) do |c|
      u = c.open("src/app.cr")
      prep = c.request("textDocument/prepareRename", {textDocument: {uri: u}, position: c.pos("src/app.cr", "message =")})
      prep["placeholder"].should eq "message"
      edit = c.request("textDocument/rename", {textDocument: {uri: u}, position: c.pos("src/app.cr", "message ="), newName: "text"})
      edit["changes"][u].as_a.size.should eq 4
      # Methods go through workspace rename.
      c.request("textDocument/prepareRename", {textDocument: {uri: u}, position: c.pos("src/app.cr", "greet")})["placeholder"].should eq "greet"
      expect_raises(Exception, /not a valid local/) do
        c.request("textDocument/rename", {textDocument: {uri: u}, position: c.pos("src/app.cr", "message ="), newName: "Text"})
      end
    end
  end
end

describe "workspace references" do
  it "finds method uses by identity across files" do
    with_client(REFS_APP, PRELUDE_FILES) do |c|
      # From the call `sq.area`: Square#area only (not Circle#area, not the
      # other program's Square#area).
      refs(c, "src/app.cr", "sq.area", 3).should eq ["app.cr:8:3", "shapes.cr:8:6"]
      # From the declaration: same set.
      refs(c, "src/shapes.cr", "area : Int32\n    SIDES", 0).should eq ["app.cr:8:3", "shapes.cr:8:6"]
      refs(c, "src/shapes.cr", "area : Int32\n    SIDES", 0, decl: false).should eq ["app.cr:8:3"]
      # Abstract def: the virtual call `s.area` on Shape.
      refs(c, "src/app.cr", "s.area", 2).should contain("app.cr:4:4")
    end
  end

  it "keeps possible references out unless asked" do
    with_client(REFS_APP, PRELUDE_FILES) do |c|
      # `other.name` (untyped param) may be Square#name: not exact.
      refs(c, "src/app.cr", "sq.name", 3).should eq ["app.cr:9:3", "shapes.cr:12:6"]
    end
    with_client(REFS_APP, PRELUDE_FILES, references: {includePossible: true}) do |c|
      refs(c, "src/app.cr", "sq.name", 3).should eq ["app.cr:9:3", "shapes.cr:12:6", "shapes.cr:30:10"]
    end
  end

  it "finds type and constant uses, including reopenings" do
    with_client(REFS_APP, PRELUDE_FILES) do |c|
      got = refs(c, "src/app.cr", "Square.new")
      got.should eq ["app.cr:7:5", "app.cr:12:5", "shapes.cr:5:6", "shapes.cr:28:6"]
      refs(c, "src/app.cr", "SIDES").should eq ["app.cr:12:13", "shapes.cr:6:2", "shapes.cr:9:4"]
    end
  end

  it "keeps the local path for locals" do
    with_client(REFS_APP, PRELUDE_FILES) do |c|
      refs(c, "src/app.cr", "sq = ").should eq ["app.cr:7:0", "app.cr:8:0", "app.cr:9:0"]
    end
  end
end

describe "ivar definitions and references" do
  it "jumps to the strongest declaration category" do
    with_client(IVAR_APP, PRELUDE_FILES) do |c|
      defs_of(c, "@name, @count", 1).should eq ["3:11"]  # property name
      defs_of(c, "@count, @price", 1).should eq ["2:2"]  # @count : Int32
      defs_of(c, "@price, @seen", 1).should eq ["5:17"]  # initialize(@price)
      defs_of(c, "@seen\n", 1).should eq ["9:4", "13:4"] # every assignment
      defs_of(c, "@count += 1", 1).should eq ["2:2"]     # inherited
    end
  end

  it "finds uses in the owner and its subtypes only" do
    with_client(IVAR_APP, PRELUDE_FILES) do |c|
      got = refs(c, "src/app.cr", "@count, @price", 1)
      got.should eq ["app.cr:2:2", "app.cr:17:17", "app.cr:23:4"] # not Other's @count
      refs(c, "src/app.cr", "@count = 5", 1).should eq ["app.cr:29:4", "app.cr:33:4"]
    end
  end

  it "completes initialize(@x) ivars from other files" do
    files = {
      "shard.yml"   => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr"  => "require \"./base\"\nclass Sub < Base\n  def f\n    @\n  end\nend\n",
      "src/base.cr" => "class Base\n  def initialize(@price : Int32)\n  end\nend\n",
    }
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      r = c.request("textDocument/completion", {textDocument: {uri: u}, position: {line: 3, character: 5}})
      r["items"].as_a.map { |i| {i["label"].as_s, i["detail"].as_s?} }.should contain({"@price", "Int32"})
    end
  end
end

describe "workspace rename" do
  it "renames a method without touching same-name methods of other types or programs" do
    with_client(REFS_APP, PRELUDE_FILES) do |c|
      # Square#area implements Shape#area: the whole family is renamed
      # (Circle#area too), the other program's Square#area is not.
      rename_edits(c, "src/app.cr", "sq.area", 3, "size").should eq [
        "app.cr:11:2-6=size", "app.cr:4:4-8=size", "app.cr:8:3-7=size",
        "shapes.cr:18:6-10=size", "shapes.cr:2:15-19=size", "shapes.cr:8:6-10=size",
      ]
      rename_edits(c, "src/app.cr", "Square::SIDES", 8, "EDGES").should eq [
        "app.cr:12:13-18=EDGES", "shapes.cr:6:2-7=EDGES", "shapes.cr:9:4-9=EDGES",
      ]
    end
  end

  it "renames an unambiguous method, a type with its reopenings, and ivars" do
    files = {
      "shard.yml"    => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr"   => "require \"./w\"\nw = Widget.new(1)\nw.render\nw.size\n",
      "src/w.cr"     => "class Widget\n  def initialize(@size : Int32)\n  end\n\n  def render : Int32\n    @size + size\n  end\n\n  def size : Int32\n    @size\n  end\nend\n\nclass Widget\n  def again\n    render\n  end\nend\n",
      "scripts/x.cr" => "class Widget\n  def render; end\nend\nWidget.new.render\n",
    }
    with_client(files, PRELUDE_FILES) do |c|
      rename_edits(c, "src/app.cr", "w.render", 2, "draw").should eq [
        "app.cr:3:2-8=draw", "w.cr:16:4-10=draw", "w.cr:5:6-12=draw",
      ]
      rename_edits(c, "src/app.cr", "Widget.new", 0, "Gadget").should eq [
        "app.cr:2:4-10=Gadget", "w.cr:14:6-12=Gadget", "w.cr:1:6-12=Gadget",
      ]
      rename_edits(c, "src/w.cr", "@size + ", 1, "@count").should eq [
        "w.cr:10:4-9=@count", "w.cr:2:17-22=@count", "w.cr:6:4-9=@count",
      ]
      u = c.open("src/w.cr")
      prep = c.request("textDocument/prepareRename", {textDocument: {uri: u}, position: c.pos("src/w.cr", "def size", 4)})
      prep["placeholder"].should eq "size"
      au = c.open("src/app.cr")
      prep = c.request("textDocument/prepareRename", {textDocument: {uri: au}, position: c.pos("src/app.cr", "Widget.new", 2)})
      prep["placeholder"].should eq "Widget"
      prep = c.request("textDocument/prepareRename", {textDocument: {uri: u}, position: c.pos("src/w.cr", "@size + ", 1)})
      prep["placeholder"].should eq "@size"
    end
  end

  it "refuses what it can't rename safely" do
    files = {
      "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => "class P\n  property x = 1\n\n  def +(o)\n    self\n  end\n\n  def go(v)\n    v.run\n  end\n\n  def run; end\nend\nP.new + P.new\n\"s\".size\n",
    }
    with_client(files, PRELUDE_FILES) do |c|
      rename_error(c, "src/app.cr", "def +", 4).should contain("operators")
      # Accessors are renamable: "accessor references and rename" below.
      rename_error(c, "src/app.cr", "def run", 4).should contain("can't be confirmed") # v.run
      # prepareRename only runs the static checks (no reference search):
      # it accepts `run`, and `rename` refuses.
      u = c.open("src/app.cr")
      prep = c.request("textDocument/prepareRename", {textDocument: {uri: u}, position: c.pos("src/app.cr", "def run", 4)})
      prep["placeholder"].should eq "run"
      expect_raises(Exception, /operators/) do
        c.request("textDocument/prepareRename", {textDocument: {uri: u}, position: c.pos("src/app.cr", "def +", 4)})
      end
      rename_error(c, "src/app.cr", "size", 0).should contain("outside the workspace")
      rename_error(c, "src/app.cr", "def go", 4, "Go").should contain("not a valid method name")
    end
  end
end

describe "accessor references and rename" do
  files = {
    "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
    "src/app.cr" => <<-CR,
      class Item
        property name = "foo"
        getter? ready = false
        getter! opt : Int32
        class_property count = 0

        def bump
          @name = "x"
          self.name += "y"
          @opt = 1
        end
      end

      record Point, x : Int32, y : Int32

      def go(item : Item, items : Array(Item))
        item.name = "bar"
        items.each &.name = "q"
        puts item.name, item.ready?, item.opt, item.opt?, Item.count
        Item.count = 2
        pt = Point.new(x: 1, y: 2)
        pt.x
      end
      CR
  }

  it "gives one set from the declaration, a getter use, a setter use and the ivar" do
    with_client(files, PRELUDE_FILES) do |c|
      decl = refs_at(c, "src/app.cr", "property name", 9)
      # decl 2, @name 8, self.name += 9, item.name = 17, &.name = 18, item.name 19
      decl.should eq ["src/app.cr:17:7", "src/app.cr:18:14", "src/app.cr:19:12", "src/app.cr:2:11", "src/app.cr:8:4", "src/app.cr:9:9"]
      refs_at(c, "src/app.cr", "puts item.name", 10).should eq decl
      refs_at(c, "src/app.cr", "item.name = ", 5).should eq decl
      refs_at(c, "src/app.cr", "@name = ", 1).should eq decl
      refs_at(c, "src/app.cr", "&.name", 2).should eq decl
    end
  end

  it "groups ? and ! accessors, class accessors and record fields" do
    with_client(files, PRELUDE_FILES) do |c|
      refs_at(c, "src/app.cr", "getter? ready", 8).should eq ["src/app.cr:19:23", "src/app.cr:3:10"]
      refs_at(c, "src/app.cr", "getter! opt", 8).should eq ["src/app.cr:10:4", "src/app.cr:19:36", "src/app.cr:19:46", "src/app.cr:4:10"]
      refs_at(c, "src/app.cr", "class_property count", 15).should eq ["src/app.cr:19:57", "src/app.cr:20:7", "src/app.cr:5:17"]
      # Record field: the getter, the ivar, and the named `new` argument.
      refs_at(c, "src/app.cr", "pt.x", 3).should eq ["src/app.cr:14:14", "src/app.cr:21:17", "src/app.cr:22:5"]
    end
  end

  it "renames every member consistently" do
    with_client(files, PRELUDE_FILES) do |c|
      out = rename_at(c, "src/app.cr", "puts item.name", 10, "title")["src/app.cr"]
      out.should contain %(property title = "foo")
      out.should contain %(@title = "x")
      out.should contain %(self.title += "y")
      out.should contain %(item.title = "bar")
      out.should contain %(&.title = "q")
      out.should contain %(puts item.title,)
      out.should_not contain "name"
      out = rename_at(c, "src/app.cr", "getter? ready", 8, "done")["src/app.cr"]
      out.should contain "getter? done = false"
      out.should contain "item.done?"
    end
  end

  it "hovers the declaration's name with the generated methods" do
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/app.cr", "property name", 9)})
      md = h["contents"]["value"].as_s
      md.should contain "def Item#name() : String"
      md.should contain "def Item#name=(name : String)"
      md.should_not contain "local variable"
    end
  end

  it "prepares rename on the base name of any member" do
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      {"property name" => 9, "item.name =" => 5, "@name = " => 1, "item.ready?" => 5}.each do |needle, shift|
        prep = c.request("textDocument/prepareRename", {textDocument: {uri: u}, position: c.pos("src/app.cr", needle, shift)})
        prep["placeholder"].as_s.should eq(needle.includes?("ready") ? "ready" : "name")
      end
    end
  end

  it "refuses invalid accessor names" do
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      expect_raises(Exception, /not a valid accessor name/) do
        c.request("textDocument/rename", {textDocument: {uri: u}, position: c.pos("src/app.cr", "property name", 9), newName: "title="})
      end
    end
  end
end

describe "calls in parameter defaults" do
  files = {
    "shard.yml"        => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
    "src/app.cr"       => "require \"./dian\"\nrequire \"./bootstrap\"\n",
    "src/dian.cr"      => <<-CR,
      class SteamClient
        def fetch : String
          "ok"
        end
      end

      module Dian
        def self.steam_client : SteamClient
          SteamClient.new
        end
      end
      CR
    "src/bootstrap.cr" => <<-CR,
      class Bootstrap
        def self.build(
          steam_client = Dian.steam_client,
        )
          steam_client
        end
      end
      CR
  }

  it "resolves definition, references, hover, and rename for class methods used in parameter defaults" do
    with_client(files, PRELUDE_FILES) do |c|
      # Go to definition on `Dian.steam_client` inside the parameter default.
      defs = c.locations("textDocument/definition", "src/bootstrap.cr", "Dian.steam_client", 5, open: true)
      defs.map { |l| "#{File.basename(l.path)}:#{l.line}:#{l.character}" }.should eq ["dian.cr:8:11"]

      # Find references on `def self.steam_client` finds the default-arg call site.
      refs(c, "src/dian.cr", "def self.steam_client", 9, decl: false).should eq ["bootstrap.cr:3:24"]
      refs(c, "src/dian.cr", "def self.steam_client", 9, decl: true).should eq ["bootstrap.cr:3:24", "dian.cr:8:11"]

      # Hover on `Dian.steam_client` inside the parameter default shows the method signature.
      u = c.open("src/bootstrap.cr")
      h = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/bootstrap.cr", "Dian.steam_client", 5)})
      h["contents"]["value"].as_s.should contain "def Dian.steam_client() : SteamClient"

      # Rename on `def self.steam_client` succeeds and updates both declaration and default-arg call site.
      rename_edits(c, "src/dian.cr", "def self.steam_client", 9, "client").should eq [
        "bootstrap.cr:3:24-36=client",
        "dian.cr:8:11-23=client",
      ]
    end
  end
end
