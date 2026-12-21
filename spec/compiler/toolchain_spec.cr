require "../spec_helper"
require "file_utils"

include ClearLS::Compiler

# Recorded from Crystal 1.22 (`crystal build --no-codegen -f json`).
private INSTANTIATION = %([{"file":"/w/src/p7.cr","line":19,"column":3,"size":5,"message":"instantiating 'Foo#greet(String)'"},{"file":"/w/src/p7.cr","line":6,"column":9,"size":0,"message":"expected argument #1 to 'String#+' to be Char or String, not Int32\\n\\nOverloads are:\\n - String#+(other : self)\\n - String#+(char : Char)"}])
private MACRO         = %([{"file":"/w/src/mac.cr","line":4,"column":1,"size":3,"message":"expanding macro"},{"file":"/w/src/mac.cr","line":4,"column":1,"size":0,"message":"expanding macro"},{"file":"/w/src/mac.cr","line":1,"column":5,"size":4,"message":"undefined method 'nope' for Int32"}])
private SYNTAX        = %([{"file":"/w/src/p7.cr","line":2,"column":3,"size":null,"message":"unexpected token: \\"1\\""}])
private WARNINGS      = <<-TEXT
  In src/two.cr:3:1

   3 | old
       ^--
  Warning: Deprecated ::old. x

  In /abs/two.cr:4:1

   4 | old
       ^--
  Warning: Deprecated ::old. x

  A total of 2 warnings were found.
  TEXT

describe Output do
  it "takes the last frame as the error and keeps the trace" do
    frames = Output.error_frames("Showing last frame.\n" + INSTANTIATION + "\n").not_nil!
    frames.size.should eq 2
    err = Output.error(frames).not_nil!
    err.severity.should eq Severity::Error
    err.frame.line.should eq 6
    err.frame.column.should eq 9
    err.message.should start_with "expected argument #1 to 'String#+'"
    err.trace.map(&.line).should eq [19]
  end

  it "reports macro expansion errors at the call site" do
    err = Output.error(Output.error_frames(MACRO).not_nil!).not_nil!
    {err.frame.line, err.frame.column, err.frame.size}.should eq({4, 1, 3})
    err.message.should eq "undefined method 'nope' for Int32"
    err.trace.should be_empty
  end

  it "accepts null sizes" do
    err = Output.error(Output.error_frames(SYNTAX).not_nil!).not_nil!
    err.frame.size.should be_nil
    err.frame.line.should eq 2
  end

  it "returns nil without a JSON array" do
    Output.error_frames("Error: Error opening file with mode 'r': 'x.cr'").should be_nil
  end

  it "parses text warnings" do
    ws = Output.warnings(WARNINGS, "/w")
    ws.map { |w| {w.file, w.frame.line, w.frame.column, w.frame.size} }.should eq [
      {"/w/src/two.cr", 3, 1, 3},
      {"/abs/two.cr", 4, 1, 3},
    ]
    ws.first.severity.should eq Severity::Warning
    ws.first.message.should eq "Deprecated ::old. x"
  end
end

describe EntryPoints do
  it "reads shard targets and picks the ones whose closure has the file" do
    root = File.tempname("clear-ls-entry")
    Dir.mkdir_p(File.join(root, "src"))
    File.write(File.join(root, "shard.yml"), "name: x\ntargets:\n  a:\n    main: src/a.cr\n  b:\n    main: src/b.cr\n  gone:\n    main: src/nope.cr\n")
    a, b, shared, solo = %w(a b shared solo).map { |n| File.join(root, "src", "#{n}.cr") }
    [a, b, shared, solo].each { |f| File.write(f, "") }
    requires = {a => [shared], b => [] of String, shared => [] of String}
    ep = EntryPoints.new(root)
    ep.targets.should eq [a, b]
    ep.for(shared) { |p| requires[p]? }.should eq [a]
    ep.for(b) { |p| requires[p]? }.should eq [b]
    ep.for(solo) { |p| requires[p]? }.should eq [solo]
  ensure
    FileUtils.rm_rf(root) if root
  end

  it "falls back to conventional src/<name>.cr for library shards without targets" do
    root = File.tempname("clear-ls-lib-entry")
    Dir.mkdir_p(File.join(root, "src", "foo-bar"))
    File.write(File.join(root, "shard.yml"), "name: foo-bar\nversion: 0.1.0\n")
    entry = File.join(root, "src", "foo-bar.cr")
    child = File.join(root, "src", "foo-bar", "util.cr")
    File.write(entry, "")
    File.write(child, "")
    requires = {entry => [child], child => [] of String}

    ep = EntryPoints.new(root)
    ep.resolved.source.should eq ClearLS::Workspace::Project::EntrySource::Convention
    ep.targets.should eq [entry]
    ep.for(child) { |p| requires[p]? }.should eq [entry]
  ensure
    FileUtils.rm_rf(root) if root
  end
end

describe ClearLS::Compiler::Job do
  it "collects output and exit status" do
    r = ClearLS::Compiler::Job.new("sh", ["-c", "echo out; echo err >&2; exit 3"]).wait
    {r.exit_code, r.stdout, r.stderr}.should eq({3, "out\n", "err\n"})
    r.completed?.should be_true
    r.success?.should be_false
  end

  it "kills on timeout and on cancel" do
    r = ClearLS::Compiler::Job.new("sleep", ["5"], timeout: 50.milliseconds).wait
    r.timed_out.should be_true
    r.completed?.should be_false
    r.elapsed.should be < 2.seconds

    job = ClearLS::Compiler::Job.new("sleep", ["5"])
    spawn { sleep 20.milliseconds; job.cancel }
    r = job.wait
    r.cancelled.should be_true
    r.elapsed.should be < 2.seconds
  end

  it "reports a missing executable" do
    r = ClearLS::Compiler::Job.new("/nonexistent/crystal", ["--version"]).wait
    r.launch_error.should_not be_nil
    r.completed?.should be_false
  end
end

describe Toolchain do
  # The one spec that runs the real compiler (~0.5 s).
  it "checks a program with the installed crystal", tags: "slow" do
    root = File.tempname("clear-ls-tc")
    Dir.mkdir_p(root)
    # The compiler reports real paths (macOS: /var is /private/var).
    root = File.realpath(root)
    File.write(File.join(root, "bad.cr"), "def bar\n  1.nope\nend\nbar\n")
    tc = Toolchain.new(ENV["CRYSTAL"]? || "crystal", root)
    result = tc.check("bad.cr").wait
    result.completed?.should be_true
    problems = Toolchain.problems(result, root)
    problems.size.should eq 1
    p = problems.first
    {p.file, p.frame.line, p.frame.column}.should eq({File.join(root, "bad.cr"), 2, 5})
    p.message.should eq "undefined method 'nope' for Int32"
  ensure
    FileUtils.rm_rf(root) if root
  end

  # The exporter keeps methods under both the client's (symlinked) root
  # and its real path: the compiler reports files it resolves from the
  # cwd (lib/ shards) by their physical path, while a single client-path
  # root drops them all (github.com/TunkShif/clear-ls issue #4).
  it "exports method facts for a workspace reached through a symlink", tags: "slow" do
    real = File.tempname("clear-ls-facts")
    link = File.tempname("clear-ls-link")
    exporter = File.tempname("clear-ls-exporter", ".cr")
    Dir.mkdir_p(File.join(real, "src"))
    Dir.mkdir_p(File.join(real, "lib", "foo", "src"))
    File.write(File.join(real, "shard.yml"), "name: app\ntargets:\n  app:\n    main: src/app.cr\n")
    File.write(File.join(real, "lib", "foo", "src", "foo.cr"), "module Foo\n  def self.hello : String\n    \"hi\"\n  end\nend\n")
    File.write(File.join(real, "src", "app.cr"), "require \"foo\"\n\nFoo.hello\n")
    # The compiler reports real paths (macOS: /var is /private/var).
    real = File.realpath(real)
    File.symlink(real, link)
    entry = File.join(link, "src", "app.cr")
    tc = Toolchain.new(ENV["CRYSTAL"]? || "crystal", real)
    hello = ->(roots : Array(String)) do
      File.write(exporter, Exporter.source(roots))
      result = tc.check(entry, [exporter]).wait
      result.success?.should be_true
      Exporter::Facts.parse(result.stdout).methods.not_nil!.find do |m|
        m.owner == "Foo" && m.header.starts_with?("hello(")
      end
    end
    hello.call([link, real]).should_not be_nil
    # The old single client-path root form found no such fact.
    hello.call([link]).should be_nil
  ensure
    FileUtils.rm_rf(real) if real
    File.delete?(link) if link
    File.delete?(exporter) if exporter
  end

  # Facts carry the materialised body: the two `delegate` overloads at one
  # line stay apart (their bodies differ, so the duplicate filter keeps
  # both), and a summary has code to read (issue #3).
  it "exports the materialised body of generated methods", tags: "slow" do
    root = File.tempname("clear-ls-body-facts")
    exporter = File.tempname("clear-ls-exporter", ".cr")
    Dir.mkdir_p(File.join(root, "src"))
    File.write(File.join(root, "shard.yml"), "name: app\ntargets:\n  app:\n    main: src/app.cr\n")
    File.write(File.join(root, "src", "app.cr"), <<-CR)
      class Box
        delegate size, to: @items
        @items = [1, 2]

        {% for name in %w(a b) %}
          def {{name.id}}_wrap
            {{name.id}}_impl
          end
        {% end %}

        def a_impl : Int32
          1
        end

        def b_impl : String
          "b"
        end
      end
      CR
    root = File.realpath(root)
    tc = Toolchain.new(ENV["CRYSTAL"]? || "crystal", root)
    File.write(exporter, Exporter.source([root]))
    result = tc.check(File.join(root, "src", "app.cr"), [exporter]).wait
    result.success?.should be_true
    methods = Exporter::Facts.parse(result.stdout).methods.not_nil!
    methods.select { |m| m.owner == "Box" && m.header.starts_with?("size(") }.map(&.body).should eq [
      "@items.size(*args, **options)",
      "@items.size(*args, **options) do |*yield_args|\n  yield *yield_args\nend",
    ]
    # Both members of the `{% for %}` point at the loop and keep their body.
    methods.find { |m| m.header.starts_with?("a_wrap(") }.not_nil!.body.should eq "a_impl"
    methods.find { |m| m.header.starts_with?("b_wrap(") }.not_nil!.body.should eq "b_impl"
  ensure
    FileUtils.rm_rf(root) if root
    File.delete?(exporter) if exporter
  end
end

describe Exporter do
  it "embeds each root with a trailing slash" do
    source = Exporter.source(["/a", "/b/"])
    source.should contain %("/a/")
    source.should contain %("/b/")
  end
end

describe Exporter::Facts do
  it "parses methods and ivars, and marks unfinished sections" do
    text = "noise\n" \
           "clear-ls:M\tFoo\tfalse\tpublic\t/w/a.cr:3:5\tfalse\t\"@x = x + 1\"\tbar(x : Int32) : String\n" \
           "clear-ls:M\t\ttrue\tprivate\t/w/b.cr:1:1\ttrue\t\"\"\tbaz()\n" \
           "clear-ls:MEND\nclear-ls:I\tFoo\t@x\t(Int32 | Nil)\n"
    facts = Exporter::Facts.parse(text)
    ms = facts.methods.not_nil!
    ms.map { |m| {m.owner, m.class_level, m.visibility, m.file, m.line, m.column, m.header} }.should eq [
      {"Foo", false, "public", "/w/a.cr", 3, 5, "bar(x : Int32) : String"},
      {"", true, "private", "/w/b.cr", 1, 1, "baz()"},
    ]
    ms.map(&.body).should eq ["@x = x + 1", nil]
    ms.map(&.abstract).should eq [false, true]
    facts.ivars.should be_nil # no IEND: the compile stopped before typing ivars
    Exporter::Facts.parse("clear-ls:MEND\nclear-ls:IEND\n").ivars.should eq [] of Exporter::IvarFact
  end

  it "unescapes the body literal" do
    # Exactly what `m.body.stringify` prints for a body that holds a string
    # literal, a tab, a newline, a backslash, an interpolation and unicode.
    body = %q{"a = \"q\"\tb\nc\\d \#{x} \u00E9 \u{1F48E}"}
    line = %(clear-ls:M\tFoo\tfalse\tpublic\t/w/a.cr:2:3\tfalse\t#{body}\tf()\nclear-ls:MEND\n)
    Exporter::Facts.parse(line).methods.not_nil!.first.body.should eq "a = \"q\"\tb\nc\\d \#{x} é 💎"
  end

  it "drops a body that is not a literal" do
    line = %(clear-ls:M\tFoo\tfalse\tpublic\t/w/a.cr:2:3\tfalse\tgarbage\tf()\nclear-ls:MEND\n)
    Exporter::Facts.parse(line).methods.not_nil!.first.body.should be_nil
  end
end

describe ClearLS::Workspace::CompilerFacts do
  it "adds only members missing from source" do
    text = "class Foo\n  getter a : Int32\n  {% for n in %w(b) %}\n    def {{n.id}}; end\n  {% end %}\n  def c; end\nend\n"
    tree = ClearLS::Items::Lower.lower(ClearLS::Syntax::Parser.new.parse(text))
    map = ClearLS::Semantics::DefMap.new
    file = ClearLS::FileId.new(0)
    map.add_file(file, tree)
    facts = ClearLS::Workspace::CompilerFacts.new([
      Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 2, 3, "a() : Int32"),
      Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 3, 3, "b()"),
      Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 6, 3, "c()"),
      Exporter::MethodFact.new("Nope", false, "public", "/w/a.cr", 6, 3, "d()"),
    ], [
      Exporter::IvarFact.new("Foo", "@a", "Int32"),
      Exporter::IvarFact.new("Foo", "@z", "String"),
    ])
    facts.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 2
    foo = map[map.lookup_path("Foo").not_nil!]
    foo.members["b"].first.item.origin.compiler?.should be_true
    foo.members["b"].first.item.range.should eq ClearLS::TextRange.new(text.index!("{%").to_u32, text.index!("{%").to_u32 + 1)
    foo.members["a"].size.should eq 1
    foo.members["c"].size.should eq 1
    foo.members["@z"].first.item.detail.should eq "String"
  end

  it "types ivars set in the type body, not those declared or inherited" do
    text = "class Foo\n  @a : Int32\n  @b = 1..2\nend\nclass Sub < Foo\nend\nlib L\n  struct S\n    x : Int32\n  end\nend\n"
    map = ClearLS::Semantics::DefMap.new
    file = ClearLS::FileId.new(0)
    map.add_file(file, ClearLS::Items::Lower.lower(ClearLS::Syntax::Parser.new.parse(text)))
    facts = ClearLS::Workspace::CompilerFacts.new([] of Exporter::MethodFact, [
      Exporter::IvarFact.new("Foo", "@a", "Int32"),
      Exporter::IvarFact.new("Foo", "@b", "Range(Int32, Int32)"),
      Exporter::IvarFact.new("Sub", "@b", "Range(Int32, Int32)"),
      Exporter::IvarFact.new("L::S", "@x", "Int32"),
    ])
    facts.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 1
    foo = map[map.lookup_path("Foo").not_nil!]
    foo.members["@a"].size.should eq 1
    foo.members["@b"].map(&.item.origin).should eq [ClearLS::Items::Origin::Source, ClearLS::Items::Origin::Compiler]
    foo.members["@b"][0].item.initializer?.should be_true
    map[map.lookup_path("Sub").not_nil!].members["@b"]?.should be_nil
  end

  it "keeps overloads that share one location" do
    text = "class Foo\n  {% for t in [Int32, String] %}\n    def add(x : {{t}}); end\n  {% end %}\nend\n"
    map = ClearLS::Semantics::DefMap.new
    file = ClearLS::FileId.new(0)
    map.add_file(file, ClearLS::Items::Lower.lower(ClearLS::Syntax::Parser.new.parse(text)))
    facts = ClearLS::Workspace::CompilerFacts.new([
      Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 2, 3, "add(x : Int32)"),
      Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 2, 3, "add(x : String)"),
    ], [] of Exporter::IvarFact)
    facts.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 2
    adds = map[map.lookup_path("Foo").not_nil!].members["add"]
    adds.compact_map(&.item.signature.try(&.params.first.restriction)).should eq ["Int32", "String"]
  end
end

describe "ClearLS::Workspace::CompilerFacts.gaps" do
  it "keeps only methods that no source item gives" do
    text = <<-CR
      class Foo
        getter a : Int32
        {% for n in %w(b c) %}
          def {{n.id}}; end
        {% end %}
        def initialize(@x : Int32); end
        def self.d; end
      end
      lib L
        fun f(x : Int32) : Int32
      end
      CR
    fact = ->(owner : String, cls : Bool, line : Int32, col : Int32, header : String) do
      Exporter::MethodFact.new(owner, cls, "public", "/s/a.cr", line, col, header)
    end
    facts = [
      fact.call("Foo", false, 2, 3, "a() : Int32"),        # getter
      fact.call("Foo", false, 3, 3, "b()"),                # {% for %}
      fact.call("Foo", false, 3, 3, "c()"),                # {% for %}
      fact.call("Foo", true, 6, 3, "new(x : Int32)"),      # from initialize
      fact.call("Foo", true, 7, 3, "d()"),                 # written
      fact.call("Foo", false, 7, 3, "d()"),                # instance d: not written
      fact.call("L", true, 10, 3, "f(x : Int32) : Int32"), # lib fun
      fact.call("Foo", false, 2, 3, "z()"),                # other file: unreadable
    ]
    facts[-1] = facts[-1].copy_with(file: "/s/missing.cr")
    gaps = ClearLS::Workspace::CompilerFacts.gaps(facts, ->(p : String) { p == "/s/a.cr" ? text.as(String?) : nil })
    gaps.map { |f| {f.class_level, f.header} }.should eq [{false, "b()"}, {false, "c()"}, {false, "d()"}]
  end
end

describe "ClearLS::Workspace::CompilerFacts macro blocks and params" do
  it "treats defs inside a {% begin %} as declared at its {%" do
    text = "class File\n  {% begin %}\n    def self.open(x : Int32) : Int32\n    end\n  {% end %}\nend\n"
    facts = [Exporter::MethodFact.new("File", true, "public", "/s/f.cr", 2, 3, "open(x : Int32) : Int32")]
    ClearLS::Workspace::CompilerFacts.gaps(facts, ->(_p : String) { text.as(String?) }).should be_empty
    map = ClearLS::Semantics::DefMap.new
    file = ClearLS::FileId.new(0)
    map.add_file(file, ClearLS::Items::Lower.lower(ClearLS::Syntax::Parser.new.parse(text)))
    ClearLS::Workspace::CompilerFacts.new(facts).apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 0
  end

  it "keeps ivar types from restricted initialize params, block params too" do
    text = "class It(T, U)\n  def initialize(@p : T, &@blk : T -> U)\n  end\nend\n"
    map = ClearLS::Semantics::DefMap.new
    file = ClearLS::FileId.new(0)
    map.add_file(file, ClearLS::Items::Lower.lower(ClearLS::Syntax::Parser.new.parse(text)))
    facts = ClearLS::Workspace::CompilerFacts.new([] of Exporter::MethodFact, [
      Exporter::IvarFact.new("It", "@p", "T"),
      Exporter::IvarFact.new("It", "@blk", "Proc(T, U)"),
    ])
    facts.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 0
  end
end

describe "Exporter.stdlib_program" do
  it "requires every top-level stdlib file except those that don't compile alone" do
    dir = File.tempname("clear-ls-stdlib")
    Dir.mkdir_p(File.join(dir, "json"))
    {"prelude", "json", "llvm", "empty", "docs_main", "xml"}.each { |n| File.write(File.join(dir, "#{n}.cr"), "") }
    Exporter.stdlib_files(dir).should eq ["json", "xml"]
    src = Exporter.stdlib_program(dir)
    src.should start_with %(require "json"\nrequire "xml"\n)
    src.should contain %(__cl_roots = [""])
    Exporter.stdlib_program(dir, prelude_only: true).should_not contain %(require ")
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end

describe "ClearLS::Workspace::CompilerFacts digests" do
  it "skips files changed since the facts were taken" do
    text = "class Foo\n  {% for n in %w(b) %}\n    def {{n.id}}; end\n  {% end %}\nend\n"
    map = ClearLS::Semantics::DefMap.new
    file = ClearLS::FileId.new(0)
    map.add_file(file, ClearLS::Items::Lower.lower(ClearLS::Syntax::Parser.new.parse(text)))
    m = [Exporter::MethodFact.new("Foo", false, "public", "/w/a.cr", 2, 3, "b()")]
    stale = ClearLS::Workspace::CompilerFacts.new(m, [] of Exporter::IvarFact, {"/w/a.cr" => ClearLS::StableHash.hash("old")})
    stale.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 0
    fresh = ClearLS::Workspace::CompilerFacts.new(m, [] of Exporter::IvarFact, {"/w/a.cr" => ClearLS::StableHash.hash(text)})
    fresh.apply(map, ->(_p : String) { file }, ->(_p : String) { text.as(String?) }).should eq 1
  end
end
