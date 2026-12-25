require "../support/feature_client"
require "../support/prelude"
require "../support/fixtures"

ALIAS_APP = {
  "src/a.cr" => <<-CR,
    module Cfg
      alias Env = Hash(String, String)
    end
    alias Env2 = Cfg::Env

    def foo : Cfg::Env?
      e = Cfg::Env.new
      f = Env2.new
      nil
    end
    CR
}

describe "aliases at use sites" do
  it "go to the alias, not its target" do
    with_client(ALIAS_APP, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      defn = ->(needle : String, shift : Int32) do
        d = c.request("textDocument/definition", {textDocument: {uri: u}, position: c.pos("src/a.cr", needle, shift)})
        d.as_a.map { |x| x["range"]["start"]["line"].as_i + 1 }
      end
      defn.call("Cfg::Env?", 6).should eq [2]
      defn.call("Env2.new", 0).should eq [4]
      defn.call("Cfg::Env\n", 6).should eq [2] # an alias's own target
      c.hover!("src/a.cr", "Cfg::Env?", 6, open: true).should contain("alias Cfg::Env = Hash(String, String)")
      # Inference still sees through: `Cfg::Env.new` is a Hash.
      c.hover!("src/a.cr", "e = ", open: true).should contain("e : Hash(String, String)")
      refs = c.request("textDocument/references", {textDocument: {uri: u}, position: c.pos("src/a.cr", "alias Env =", 6), context: {includeDeclaration: true}})
      refs.as_a.map { |x| x["range"]["start"]["line"].as_i + 1 }.should eq [2, 4, 6, 7]
    end
  end
end

describe "alias names in hints and hover" do
  files = {
    "src/a.cr" => <<-CR,
      alias Names = Array(String)

      def find_names(ok : Bool) : Names?
        ok ? ["a"] : nil
      end

      def names : Names
        ["a"]
      end

      def go(ok : Bool, n : Names)
        a = find_names(ok)
        b = ok ? names : nil
        c = ok ? names : ["b"]
        d = ok ? names : 1
        e = n
        f = a
        g = names.map { |s| s }
        if a
          h = a
        end
      end
      CR
  }

  it "keeps the alias where every joined value carries it" do
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 30, character: 0}}})
      # First hint per line (the local's; `g = names.map { |s| }` also hints `s`).
      by_line = {} of Int32 => String
      hints.as_a.each { |h| by_line[h["position"]["line"].as_i + 1] ||= h["label"].as_s }
      by_line[12].should eq ": Names?"
      by_line[13].should eq ": Names?"
      by_line[14].should eq ": Array(String)"
      by_line[15].should eq ": Names | Int32"
      by_line[16].should eq ": Names"
      by_line[17].should eq ": Names?"
      by_line[18].should eq ": Array(String)" # map: inferred, not written
      by_line[20].should eq ": Names"         # narrowed by `if a`
    end
  end

  it "hovers with the expansion and turns off with inlayHints.aliases" do
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      md = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/a.cr", "a = find")})["contents"]["value"].as_s
      md.should contain "a : Names?"
      md.should contain "= `Array(String)?`"
      c.notify("workspace/didChangeConfiguration", {settings: {clearLs: {inlayHints: {aliases: false}}}})
      md = c.request("textDocument/hover", {textDocument: {uri: u}, position: c.pos("src/a.cr", "a = find")})["contents"]["value"].as_s
      md.should contain "a : Array(String)?"
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 30, character: 0}}})
      hints.as_a.none?(&.["label"].as_s.includes?("Names")).should be_true
    end
  end
end

describe "alias names inside generics" do
  files = {
    "src/a.cr" => <<-CR,
      alias Id = Int32 | String

      class Foo
        getter id : Id = 233
      end

      def go(h : Hash(String, Id))
        foo = Foo.new
        id = foo.id
        xs = [] of Id
        x = xs.first
        ys = [x]
        v = h["a"]
        xs.each { |e| p e }
        n = xs.size
        m = xs.map { |e| e.to_s }
        maybe = xs.first?
      end
      CR
  }

  it "spells the alias at any depth and through generic results" do
    with_client(files, PRELUDE_FILES) do |c|
      u = c.open("src/a.cr")
      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 30, character: 0}}})
      got = hints.as_a.map { |h| "#{h["position"]["line"].as_i + 1}#{h["label"].as_s}" }
      got.should contain "9: Id"
      got.should contain "10: Array(Id)"
      got.should contain "11: Id"
      got.should contain "12: Array(Id)"
      got.should contain "13: Id"
      got.should contain "14: Id"    # block param
      got.should contain "15: Int32" # unrelated result stays plain
      got.should contain "16: Array(String)"
      got.should contain "17: Id?"
    end
  end

  # Pattern credit: sol-vin/wavellite (https://github.com/sol-vin/wavellite, MIT).
  it "hovers recursive type aliases narrowed through exhaustive case ... in" do
    rec_files = {
      "src/a.cr" => <<-CR,
        alias Expr = Int32 | Tuple(Symbol, Array(Expr))

        def eval_expr(node : Expr) : Int32
          case node
          in Int32
            num = node
            num
          in Tuple(Symbol, Array(Expr))
            pair = node
            0
          end
        end

        def use_expr(e : Expr)
          res = eval_expr(e)
          res
        end
        CR
    }
    with_client(rec_files, PRELUDE_FILES) do |c|
      c.open("src/a.cr")
      c.hover!("src/a.cr", "num = node").should contain("num : Int32")
      c.hover!("src/a.cr", "pair = node").should contain("Tuple(Symbol, Array(Expr))")
      c.hover!("src/a.cr", "res = eval_expr").should contain("res : Int32")
    end
  end
end
