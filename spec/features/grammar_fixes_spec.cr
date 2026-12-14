require "../support/feature_client"
require "../support/prelude"

# Constructs that clear-ls's own tree-sitter-crystal grammar handles,
# checked through lowering, types and navigation.
private def grammar_defs(c : FeatureClient, needle : String, shift = 0) : Array(Int32)
  c.locations("textDocument/definition", "src/app.cr", needle, shift).map(&.line)
end

describe "self as a fun param" do
  it "lowers both params and types the call" do
    src = <<-CR
      lib LibTS
        enum SymbolType
          Regular
        end
        type Language = Void*
        fun symbol_type(self : Language*, symbol : UInt16) : SymbolType
      end

      def run(lang : LibTS::Language*)
        t = LibTS.symbol_type(lang, 1_u16)
      end
      CR
    tree = Syntax::Parser.new.parse(src)
    items = Items::Lower.lower(tree)
    items.recovered.should be_false
    fun_item = items.items[0].children.find! { |i| i.kind.fun? }
    fun_item.signature.not_nil!.params.map { |p| {p.name, p.restriction} }.should eq [{"self", "Language*"}, {"symbol", "UInt16"}]
    with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "symbol_type(lang").not_nil!.should start_with("```crystal\nfun LibTS.symbol_type(self : Language*, symbol : UInt16) : SymbolType\n```")
      c.hover("src/app.cr", "t = ").not_nil!.should start_with("```crystal\nt : LibTS::SymbolType\n```")
      grammar_defs(c, "symbol_type(lang").should eq [6]
    end
  end
end

describe "short-block assignment" do
  src = <<-CR
    class Conn
      property name : String = ""
      property count : Int32 = 0
    end

    def run(c : Conn?, cs : Array(Conn))
      c.try &.name = "x"
      cs.each &.count += 1
      cs.each(&.name=("y"))
    end
    CR

  it "parses without errors and lowers the setter call" do
    tree = Syntax::Parser.new.parse(src)
    tree.root.has_error?.should be_false
  end

  it "resolves, references and renames the setter through `&.x = v`" do
    with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      c.hover("src/app.cr", "name = \"x\"").not_nil!.should start_with("```crystal\ndef Conn#name=(name : String)\n```")
      grammar_defs(c, "name = \"x\"").should eq [2]
      grammar_defs(c, "count += 1").should eq [3]
      refs = c.request("textDocument/references", {textDocument: {uri: u}, position: c.pos("src/app.cr", "name : String"), context: {includeDeclaration: true}})
      refs.as_a.map { |l| l["range"]["start"]["line"].as_i + 1 }.sort.should eq [2, 7, 9]
      r = c.request("textDocument/rename", {textDocument: {uri: u}, position: c.pos("src/app.cr", "name : String"), newName: "title"})
      r["changes"][u].as_a.map { |e| e["range"]["start"]["line"].as_i + 1 }.sort.should eq [2, 7, 9]
    end
  end
end

describe "keywords as accessor names" do
  src = <<-CR
    struct Span(B, E)
      getter begin : B
      getter end : E
      getter? select : Bool = true
      property ensure : Int32? = nil

      def initialize(@begin : B, @end : E)
      end
    end

    record Pair, begin : Int32, end : Int32

    class After
      def later; end
    end

    def run(s : Span(Int32, String), p : Pair)
      a = s.begin
      b = s.end
      c = p.begin
    end
    CR

  it "lowers the accessors and keeps what follows" do
    tree = Syntax::Parser.new.parse(src)
    tree.root.has_error?.should be_false
    items = Items::Lower.lower(tree)
    span = items.items.find! { |i| i.name == "Span" }
    names = span.children.select(&.kind.def?).map(&.name)
    names.should contain("begin")
    names.should contain("end")
    names.should contain("select?")
    names.should contain("ensure=")
    span.children.find! { |i| i.name == "begin" }.name_range.should eq TextRange.new(src.index!("begin : B").to_u32, src.index!("begin : B").to_u32 + 5)
    pair = items.items.find! { |i| i.name == "Pair" }
    pair.children.select(&.kind.def?).map(&.name).should eq ["initialize", "begin", "end"]
    items.items.map(&.name).should contain("After")
  end

  it "types and navigates calls of keyword-named accessors" do
    with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "a = ").not_nil!.should start_with("```crystal\na : Int32\n```")
      c.hover("src/app.cr", "b = ").not_nil!.should start_with("```crystal\nb : String\n```")
      c.hover("src/app.cr", "c = ").not_nil!.should start_with("```crystal\nc : Int32\n```")
      grammar_defs(c, "begin\n  b =").should eq [2]
    end
  end
end

describe "`#<` inside a regex" do
  src = <<-'CR'
    class A
      def a(x : String)
        x =~ /\A#<A:0x\h+>\z/
      end

      def b; end
    end

    class After
      def later; end
    end
    CR

  it "keeps the regex closed and the items after it" do
    tree = Syntax::Parser.new.parse(src)
    tree.root.has_error?.should be_false
    items = Items::Lower.lower(tree)
    items.recovered.should be_false
    items.items.map(&.name).should eq ["A", "After"]
    items.items[0].children.select(&.kind.def?).map(&.name).should eq ["a", "b"]
  end
end

describe "unnamed proc-type fun param" do
  it "lowers `(T*) -> R` as one param" do
    src = <<-CR
      lib LibBio
        type Bio = Void*
        fun meth_set_create(Bio*, (Bio*) -> Int32) : Int32
        fun after(x : Int32) : Int32
      end
      CR
    tree = Syntax::Parser.new.parse(src)
    tree.root.has_error?.should be_false
    items = Items::Lower.lower(tree)
    funs = items.items[0].children.select(&.kind.fun?)
    funs.map(&.name).should eq ["meth_set_create", "after"]
    funs[0].signature.not_nil!.params.map(&.restriction).should eq ["Bio*", "(Bio*) -> Int32"]
  end
end

describe "underscore call argument" do
  it "keeps the call's block and its param" do
    src = <<-CR
      class Abbrev
        def code : Int32
          1
        end
      end

      def each_abbrev(bytes : Bytes, n, & : Abbrev ->) : Nil
      end

      def lookup(bytes : Bytes)
        each_abbrev(bytes, _) do |abbrev|
          c = abbrev.code
        end
      end
      CR
    tree = Syntax::Parser.new.parse(src)
    tree.root.has_error?.should be_false
    with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "c = ").not_nil!.should start_with("```crystal\nc : Int32\n```")
      grammar_defs(c, "each_abbrev(bytes, _)").should eq [7]
    end
  end
end

describe "index on a short-block call" do
  it "types `&.pos[k]?` and `&.[i]` and navigates the indexed call", tags: "slow" do
    src = <<-CR
      class F
        def pos : Hash(String, Int32)
          {"a" => 1}
        end
      end

      def run(f : F?, fs : Array(F), xss : Array(Array(Int32)))
        a = f.try(&.pos["a"]?)
        b = fs.map &.pos["a"]
        d = xss.map(&.[0])
        e = xss.map(&.[0]?)
      end
      CR
    Syntax::Parser.new.parse(src).root.has_error?.should be_false
    c = FeatureClient.new({"src/app.cr" => src}, real_stdlib: true)
    begin
      c.open("src/app.cr")
      c.hover("src/app.cr", "a = ").not_nil!.should start_with("```crystal\na : Int32?\n```")
      c.hover("src/app.cr", "b = ").not_nil!.should start_with("```crystal\nb : Array(Int32)\n```")
      c.hover("src/app.cr", "d = ").not_nil!.should start_with("```crystal\nd : Array(Int32)\n```")
      c.hover("src/app.cr", "e = ").not_nil!.should start_with("```crystal\ne : Array(Int32?)\n```")
      grammar_defs(c, "pos[\"a\"]?").should eq [2]
    ensure
      c.cleanup
    end
  end
end

describe "trailing comma after a parenless call" do
  it "keeps the hash and what follows" do
    src = <<-CR
      def f(x : String) : Int32
        1
      end

      def run
        h = {
          "a" => f "x",
        }
      end

      def after; end
      CR
    tree = Syntax::Parser.new.parse(src)
    tree.root.has_error?.should be_false
    Items::Lower.lower(tree).items.map(&.name).should eq ["f", "run", "after"]
    with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "h = ").not_nil!.should start_with("```crystal\nh : Hash(String, Int32)\n```")
    end
  end
end

private def decode_tokens(data : Array(JSON::Any)) : Array({Int32, Int32, Int32, Int32, Int32})
  line = col = 0
  data.map(&.as_i).each_slice(5).map do |(dl, dc, len, t, m)|
    line += dl
    col = dl == 0 ? col + dc : dc
    {line, col, len, t, m}
  end.to_a
end

describe "keyword named call arguments and keyword type declarations" do
  it "parses keyword named args (if:, unless:, with:) cleanly without breaking regexes or following defs" do
    src = <<-'CR'
      class SaveUser
        def self.before_save(**opts, &block)
        end

        def self.validate_format_of(field, **opts)
        end

        before_save(if: nil, unless: nil) do
          x = 1
        end

        validate_format_of(:color, with: /\A#[0-9a-fA-F]{6}\z/)

        def after_method : Int32
          1
        end
      end

      def run(s : SaveUser)
        r = s.after_method
      end
      CR
    tree = Syntax::Parser.new.parse(src)
    tree.root.has_error?.should be_false
    items = Items::Lower.lower(tree)
    items.recovered.should be_false
    save_user = items.items.find! { |i| i.name == "SaveUser" }
    save_user.children.select(&.kind.def?).map(&.name).should eq ["before_save", "validate_format_of", "after_method"]

    with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "r = ").not_nil!.should start_with("```crystal\nr : Int32\n```")
    end
  end

  it "exposes clean keyword var names from TypeDeclaration in macros without trailing colons" do
    src = <<-CR
      macro kw_fields(*props)
        {% for p in props %}
          def {{p.var}} : {{p.type}}
            raise "x"
          end
        {% end %}
      end

      class ZoneTransition
        kw_fields when : Int64, end : Int32
      end

      def run(z : ZoneTransition)
        a = z.when
        b = z.end
      end
      CR
    tree = Syntax::Parser.new.parse(src)
    tree.root.has_error?.should be_false

    with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "a = ").not_nil!.should start_with("```crystal\na : Int64\n```")
      c.hover("src/app.cr", "b = ").not_nil!.should start_with("```crystal\nb : Int32\n```")
    end
  end
end

describe "half-typed assignment before block end or clause keyword" do
  it "keeps block param inlay hints and semantic tokens across u.foo = edits" do
    clean_src = <<-CR
      class User
        property foo : String = ""
      end

      def produce(& : String ->)
        yield "hi"
      end

      def run
        produce do |x|
          u = User.new
          u.foo = "ok"
        end
      end
      CR
    broken_src = clean_src.sub(%{u.foo = "ok"}, "u.foo =")

    with_client({"src/app.cr" => clean_src}, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      x_line = clean_src.lines.index! { |l| l.includes?("produce do |x|") }
      u_line = clean_src.lines.index! { |l| l.includes?("u = User.new") }

      hints = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 20, character: 0}}}).as_a
      hints.map { |h| {h["position"]["line"].as_i, h["label"].as_s} }.should contain({x_line, ": String"})

      toks = decode_tokens(c.request("textDocument/semanticTokens/full", {textDocument: {uri: u}})["data"].as_a)
      toks.should_not be_empty

      c.notify("textDocument/didChange", {
        textDocument:   {uri: u, version: 2},
        contentChanges: [{text: broken_src}],
      })

      hints2 = c.request("textDocument/inlayHint", {textDocument: {uri: u}, range: {start: {line: 0, character: 0}, end: {line: 20, character: 0}}}).as_a
      hints2.map { |h| {h["position"]["line"].as_i, h["label"].as_s} }.should contain({x_line, ": String"})

      toks2 = decode_tokens(c.request("textDocument/semanticTokens/full", {textDocument: {uri: u}})["data"].as_a)
      toks2.any? { |t| t[0] == x_line }.should be_true
      toks2.any? { |t| t[0] == u_line }.should be_true
    end
  end

  it "keeps elsif branches intact after half-typed assignment" do
    src = <<-CR
      def check(a : Bool, b : Bool)
        if a
          y =
        elsif b
          z = 1
        end
      end
      CR
    with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
      c.open("src/app.cr")
      c.hover("src/app.cr", "z = ").not_nil!.should start_with("```crystal\nz : Int32\n```")
    end
  end
end

describe "declarations as macro call arguments" do
  it "keeps enclosed and following methods and passes Def metadata to the macro" do
    src = <<-CR
      macro memoize(method)
        def {{method.name}} : {{method.return_type}}
          {{method.body}}
        end
      end

      class Service
        memoize def foo : Int32
          1
        end

        private memoize def secret(x : Int32) : String
          "s"
        end

        def bar : String
          "hi"
        end
      end

      def use(s : Service)
        a = s.foo
        b = s.bar
      end
      CR
    tree = Syntax::Parser.new.parse(src)
    tree.root.has_error?.should be_false
    items = Items::Lower.lower(tree)
    items.items.map(&.name).should eq ["memoize", "Service", "use"]
    service_item = items.items.find! { |i| i.name == "Service" }
    service_item.children.select(&.kind.def?).map(&.name).should eq ["bar"]

    with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
      u = c.open("src/app.cr")
      syms = c.request("textDocument/documentSymbol", {textDocument: {uri: u}}).as_a
      srv = syms.find! { |s| s["name"] == "Service" }
      srv_children = srv["children"].as_a.map(&.["name"].as_s)
      srv_children.should contain("foo")
      srv_children.should contain("secret")
      srv_children.should contain("bar")
      c.hover("src/app.cr", "a = ").not_nil!.should start_with("```crystal\na : Int32\n```")
      c.hover("src/app.cr", "b = ").not_nil!.should start_with("```crystal\nb : String\n```")
    end
  end
end

describe "empty and half-typed collection literals" do
  it "keeps class structure and infers empty Hash/Array without swallowing following defs" do
    ["{}", "[]"].each do |lit|
      expected = lit == "{}" ? "Hash(?, ?)" : "Array(?)"
      src = <<-CR
        class A
          def m
            e = #{lit}
          end

          def n
            b = 2
          end
        end
        CR
      tree = Syntax::Parser.new.parse(src)
      tree.root.has_error?.should be_false

      with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
        u = c.open("src/app.cr")
        syms = c.request("textDocument/documentSymbol", {textDocument: {uri: u}}).as_a
        klass = syms.find! { |s| s["name"] == "A" }
        klass["children"].as_a.map(&.["name"].as_s).should eq ["m", "n"]
        c.hover("src/app.cr", "b = ").not_nil!.should start_with("```crystal\nb : Int32\n```")
        c.hover("src/app.cr", "e = ").not_nil!.should start_with("```crystal\ne : #{expected}\n```")
        c.hover("src/app.cr", "def m", shift: 4).not_nil!.should contain("→ `#{expected}` (inferred)")
      end
    end
  end

  it "does not steal the next line's RHS for top-level empty {} or []" do
    ["{}", "[]"].each do |lit|
      expected = lit == "{}" ? "Hash(?, ?)" : "Array(?)"
      src = <<-CR
        x = 1
        e = #{lit}
        y = x
        CR
      with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
        c.open("src/app.cr")
        e_hover = c.hover("src/app.cr", "e = ").not_nil!
        e_hover.should start_with("```crystal\ne : #{expected}\n```")
        e_hover.should_not contain("Int32")
        c.hover("src/app.cr", "y = ").not_nil!.should start_with("```crystal\ny : Int32\n```")
      end
    end
  end

  it "keeps surrounding defs and following statements intact for half-typed of clauses" do
    [
      "{} of",
      "{} of String",
      "{} of String =>",
      "[] of",
    ].each do |lit|
      src = <<-CR
        class A
          def m
            e = #{lit}
            a = 1
          end

          def n
            b = 2
          end
        end
        CR
      with_client({"src/app.cr" => src}, PRELUDE_FILES) do |c|
        u = c.open("src/app.cr")
        syms = c.request("textDocument/documentSymbol", {textDocument: {uri: u}}).as_a
        klass = syms.find! { |s| s["name"] == "A" }
        klass["children"].as_a.map(&.["name"].as_s).should eq ["m", "n"]
        c.hover("src/app.cr", "a = ").not_nil!.should start_with("```crystal\na : Int32\n```")
        c.hover("src/app.cr", "b = ").not_nil!.should start_with("```crystal\nb : Int32\n```")
        if lit == "{} of String =>"
          c.hover("src/app.cr", "e = ").not_nil!.should start_with("```crystal\ne : Hash(String, ?)\n```")
        end
      end
    end
  end
end
