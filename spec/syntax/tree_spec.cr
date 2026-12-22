require "../spec_helper"

include ClearLS
include ClearLS::Syntax

private SAMPLE = <<-CR
  module Greeting
    class Greeter < Base
      include Comparable(Greeter)

      def initialize(@name : String, loud = false)
      end

      def greet(io : IO, *args, **opts, &block) : Nil
        if @name.empty?
          io << "hello, 中文 😀"
        else
          [1, 2, 3].each { |x| io << x * 2 }
        end
      end
    end
  end
  CR

describe Syntax::Parser do
  parser = Syntax::Parser.new

  it "parses into typed kinds and fields" do
    tree = parser.parse(SAMPLE)
    tree.has_error?.should be_false
    root = tree.root
    root.kind.should eq Kind::Expressions

    mod = root.named_child(0).not_nil!
    mod.kind.should eq Kind::ModuleDef
    mod.field(Field::Name).not_nil!.text.should eq "Greeting"

    cls = mod.field(Field::Body).not_nil!.named_child(0).not_nil!
    cls.kind.should eq Kind::ClassDef
    cls.field(Field::Superclass).not_nil!.text.should eq "Base"

    defs = [] of Node
    root.walk { |n| defs << n if n.kind.method_def?; true }
    defs.map { |d| d.field(Field::Name).not_nil!.text }.should eq ["initialize", "greet"]
    params = defs[1].field(Field::Params).not_nil!.named_children.map(&.kind)
    params.should eq [Kind::Param, Kind::SplatParam, Kind::DoubleSplatParam, Kind::BlockParam]
  end

  it "keeps byte ranges consistent with text" do
    tree = parser.parse(SAMPLE)
    str = nil
    tree.root.walk { |n| str ||= n if n.kind.string_node?; true }
    str.not_nil!.text.should eq %("hello, 中文 😀")
  end

  it "finds descendants by byte offset" do
    tree = parser.parse(SAMPLE)
    off = SAMPLE.byte_index("greet").not_nil!.to_u32
    leaf = tree.root.descendant(off + 2).not_nil!
    leaf.kind.should eq Kind::Identifier
    leaf.parent.not_nil!.kind.should eq Kind::MethodDef
  end

  it "recovers from syntax errors with local ERROR/MISSING nodes" do
    # Incomplete code typed in the middle of a class keeps later defs.
    ["    x.\n", "    if x\n", "    y = \n"].each do |broken|
      tree = parser.parse("class A\n  def foo\n#{broken}  end\n  def bar; end\nend\n")
      tree.has_error?.should be_true
      names = [] of String
      tree.root.walk do |n|
        names << n.field(Field::Name).not_nil!.text if n.kind.method_def? && n.field(Field::Name)
        true
      end
      names.should eq ["foo", "bar"]
    end
  end

  it "keeps following defs after an unclosed parameter list" do
    tree = parser.parse("class A\n  def foo(\n  end\n  def bar; end\nend\n")
    tree.has_error?.should be_true
    klass = tree.root.named_children.find! { |n| n.kind.class_def? }
    klass.field_text(Field::Name).should eq "A"
    body = klass.field(Field::Body).not_nil!
    methods = body.named_children.select(&.kind.method_def?).map(&.field_text(Field::Name))
    methods.should eq ["foo", "bar"]
  end

  it "maps ERROR nodes to Kind::Error" do
    tree = parser.parse("def x(\n")
    found = false
    tree.root.walk { |n| found = true if n.error? && n.kind.error?; true }
    found.should be_true
  end

  it "reparses incrementally and reports changed ranges" do
    old = parser.parse(SAMPLE)
    off = SAMPLE.byte_index("[1, 2, 3]").not_nil!.to_u32
    tree = parser.reparse(old, [TextEdit.new(TextRange.new(off + 1, off + 2), "10")])
    tree.text.should contain("[10, 2, 3]")
    tree.root.sexp.should eq parser.parse(tree.text).root.sexp
    old.text.should eq SAMPLE

    edit = TextEdit.insert(off, "x = 1; ")
    ranges = parser.reparse(old, [edit]).changed_ranges.not_nil!
    ranges.should_not be_empty
    ranges.all? { |r| r.start >= SAMPLE.byte_index("def greet").not_nil! }.should be_true
  end

  it "applies sequential edits like LSP incremental sync" do
    old = parser.parse("a = 1\n")
    edits = [TextEdit.insert(5, "\nb = 2"), TextEdit.new(TextRange.new(0, 1), "abc")]
    tree = parser.reparse(old, edits)
    tree.text.should eq "abc = 1\nb = 2\n"
    tree.root.sexp.should eq parser.parse(tree.text).root.sexp
  end

  it "matches a fresh parse after random edits (property)", tags: "slow" do
    rng = Random.new(7)
    snippets = ["def ", "end", "\n", "(", ")", " if x", "中", "😀", "\"", "#{", "}",
                "do |a|", "x.y", "@z", "1", " ", "class B", ":sym", "[]"]
    20.times do
      tree = parser.parse(SAMPLE)
      30.times do
        size = tree.text.bytesize
        a = rng.rand(0..size)
        b = Math.min(size, a + rng.rand(0..8))
        # Keep edits on character boundaries, like a real editor.
        bytes = tree.text.to_slice
        while a < size && bytes[a] & 0xC0 == 0x80
          a -= 1
        end
        b = Math.max(a, b)
        while b < size && bytes[b] & 0xC0 == 0x80
          b += 1
        end
        insert = rng.rand < 0.3 ? "" : snippets.sample(rng)
        tree = parser.reparse(tree, [TextEdit.new(TextRange.new(a.to_u32, b.to_u32), insert)])
        tree.root.sexp.should eq parser.parse(tree.text).root.sexp
      end
    end
  end
end

describe "Syntax helpers" do
  parser = Syntax::Parser.new

  it "skips punctuation tagged with a field" do
    tree = parser.parse("def f(x : Int32 = 1) : String; end")
    m = tree.root.named_child(0).not_nil!
    m.field(Field::Type).not_nil!.text.should eq "String"
    param = m.field(Field::Params).not_nil!.named_child(0).not_nil!
    param.field_text(Field::Type).should eq "Int32"
    param.field_text(Field::Default).should eq "1"
  end

  it "parses selected ranges in original coordinates" do
    text = "{% if a %}\n  class W; end\n{% end %}\nclass X; end\n"
    start = text.index!("class W").to_u32
    tree = parser.parse_ranges(text, [TextRange.new(start, start + 12)])
    cls = tree.root.named_child(0).not_nil!
    cls.kind.should eq Kind::ClassDef
    cls.field_text(Field::Name).should eq "W"
    cls.start_byte.should eq start
    # The parser is reusable for full parses afterwards.
    parser.parse(text).root.named_child_count.should eq 2
  end
end

describe "Syntax::Tree#node_at" do
  parser = Parser.new
  text = <<-CR
    class W
      {% if flag?(:linux) %}
        def a
          x = 1
        end
      {% elsif flag?(:win32) %}
        y = 2
      {% else %}
        z = {{ v }}
      {% end %}
    end
    CR

  it "finds nodes inside a plain branch in the branch's own parse" do
    tree = parser.parse(text)
    at = text.index!("x = 1").to_u32
    tree.root.descendant(at, at, named: true).not_nil!.kind.should eq Kind::MacroContent
    node = tree.node_at(at, named: true).not_nil!
    node.kind.should eq Kind::Identifier
    node.text.should eq "x"
    node.start_byte.should eq at
    # Parent walks leave the branch: def, branch root, then the outer tree.
    kinds = [] of Kind
    n = node.as(Node?)
    while p = n
      kinds << p.kind
      n = p.parent
    end
    kinds.should eq [Kind::Identifier, Kind::Assign, Kind::Expressions, Kind::MethodDef,
                     Kind::Expressions, # branch root
                     Kind::Expressions, # branch body in the outer tree
                     Kind::MacroIf, Kind::Expressions, Kind::ClassDef, Kind::Expressions]
    # One parse per branch: both lookups share the branch tree.
    tree.node_at(text.index!("1\n").to_u32).not_nil!.tree.should be tree.node_at(at).not_nil!.tree
  end

  it "reaches `elsif` branches; keeps branches with `{{ }}` and conditions as they are" do
    tree = parser.parse(text)
    tree.node_at(text.index!("y = 2").to_u32, named: true).not_nil!.text.should eq "y"
    tree.node_at(text.index!("z = ").to_u32, named: true).not_nil!.kind.should eq Kind::MacroContent
    tree.node_at(text.index!("linux").to_u32, named: true).not_nil!.tree.should be tree
    tree.node_at(text.index!("class").to_u32).not_nil!.tree.should be tree
  end
end

describe "Syntax.heredoc_body_for" do
  parser = Syntax::Parser.new

  it "pairs single and multi-heredoc starts to their bodies in FIFO order and returns nil when missing" do
    single_src = "help <<-TEXT\n  hello\nTEXT\n"
    single_tree = parser.parse(single_src)
    starts = [] of Node
    single_tree.root.walk do |n|
      starts << n if n.kind.heredoc_start?
      true
    end
    starts.size.should eq 1
    body = Syntax.heredoc_body_for(starts[0]).not_nil!
    body.kind.heredoc_body?.should be_true
    body.text.should contain "hello"

    pair_src = "pair(<<-A, <<-B)\n  first\nA\n  second\nB\n"
    pair_tree = parser.parse(pair_src)
    pair_starts = [] of Node
    pair_tree.root.walk do |n|
      pair_starts << n if n.kind.heredoc_start?
      true
    end
    pair_starts.size.should eq 2
    first_body = Syntax.heredoc_body_for(pair_starts[0]).not_nil!
    second_body = Syntax.heredoc_body_for(pair_starts[1]).not_nil!
    first_body.text.should contain "first"
    first_body.text.should_not contain "second"
    second_body.text.should contain "second"
    second_body.text.should_not contain "first"

    missing_src = "pair(<<-A, <<-B)\n  first\nA\n"
    missing_tree = parser.parse(missing_src)
    missing_starts = [] of Node
    missing_tree.root.walk do |n|
      missing_starts << n if n.kind.heredoc_start?
      true
    end
    missing_starts.size.should eq 2
    Syntax.heredoc_body_for(missing_starts[0]).should_not be_nil
    Syntax.heredoc_body_for(missing_starts[1]).should be_nil
  end

  it "pairs heredocs across backslash line continuations" do
    src = "x = <<-A + \\\n  <<-B\n  first\n  A\n  second\n  B\n"
    tree = parser.parse(src)
    starts = [] of Node
    tree.root.walk do |n|
      starts << n if n.kind.heredoc_start?
      true
    end
    starts.size.should eq 2
    Syntax.heredoc_body_for(starts[0]).not_nil!.text.should contain "first"
    Syntax.heredoc_body_for(starts[1]).not_nil!.text.should contain "second"
  end
end

describe "Syntax::Node trivia filtering" do
  parser = Syntax::Parser.new

  it "skips comments, heredoc bodies, and loc pragmas in named_children while keeping ERROR nodes" do
    src = "{\n  # note\n  #<loc:push>\n  \"a\" => <<-A,\n    hello\n    A\n  #<loc:pop>\n}\n"
    hash = parser.parse(src).root.named_child(0).not_nil!
    hash.kind.should eq Kind::HashNode
    hash.named_child_count.should eq 1
    hash.named_children.map(&.kind).should eq [Kind::HashEntry]
    hash.named_child(0).not_nil!.kind.should eq Kind::HashEntry
    hash.named_child(1).should be_nil
    hash.raw_named_child_count.should eq 5
    hash.raw_named_children.map(&.kind).should eq [
      Kind::Comment, Kind::LocPragmaPush, Kind::HashEntry, Kind::HeredocBody, Kind::LocPragmaPop,
    ]
    hash.raw_named_children.count(&.trivia?).should eq 4

    # Tree-sitter marks ERROR as `extra?`, so trivia? must still keep ERROR visible.
    err_root = parser.parse("{\n  # c\n  \"a\" => <<-A,\n    hi\n    A\n  foo(\n").root
    err = err_root.named_child(0).not_nil!
    err.kind.should eq Kind::Error
    err.extra?.should be_true
    err.trivia?.should be_false
  end
end

describe "Syntax::Parser pooling" do
  it "reuses pooled parsers sequentially and hands distinct parsers to nested borrows" do
    first_id = Syntax::Parser.borrow(&.object_id)
    second_id = Syntax::Parser.borrow(&.object_id)
    second_id.should eq first_id

    outer_id = 0_u64
    inner_id = 0_u64
    Syntax::Parser.borrow do |outer|
      outer_id = outer.object_id
      Syntax::Parser.borrow do |inner|
        inner_id = inner.object_id
      end
    end
    outer_id.should_not eq inner_id
    Syntax::Parser.pool_size.should be >= 2
  end

  it "disposes transient trees deterministically in with_tree and with_ranges" do
    before = Syntax::Tree.live_count
    kind = Syntax::Parser.with_tree("def foo; 1; end\n") do |tree|
      Syntax::Tree.live_count.should eq before + 1
      tree.root.named_child(0).not_nil!.kind
    end
    kind.should eq Kind::MethodDef
    Syntax::Tree.live_count.should eq before

    expect_raises(Exception, "boom") do
      Syntax::Parser.with_ranges("def a; 1; end\ndef b; 2; end\n", [TextRange.new(0_u32, 13_u32)]) do |tree|
        Syntax::Tree.live_count.should eq before + 1
        tree.root.named_child(0).not_nil!.kind.should eq Kind::MethodDef
        raise "boom"
      end
    end
    Syntax::Tree.live_count.should eq before
  end

  it "supports concurrent parallel borrows and caps pool size" do
    workers = 4
    ctx = Fiber::ExecutionContext::Parallel.new("parser-pool-spec", workers)
    done = Channel(Bool).new(workers)
    workers.times do |w|
      ctx.spawn do
        ok = true
        25.times do |i|
          Syntax::Parser.with_tree("def f_#{w}_#{i}; #{i}; end\n") do |tree|
            ok &&= !tree.has_error? && tree.root.named_child(0).try(&.kind.method_def?) == true
          end
        end
        done.send(ok)
      end
    end
    workers.times { done.receive.should be_true }
    Syntax::Parser.pool_size.should be <= Syntax::Parser::MAX_POOL
  end
end
