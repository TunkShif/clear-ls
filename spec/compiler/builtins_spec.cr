require "../spec_helper"
require "../support/feature_client"
require "file_utils"

# Methods the compiler defines with no location (Phase 20 decision 9):
# they are in neither source nor facts, so each one must resolve through
# a clear-ls rule or be a listed gap. A builtin added by a later Crystal
# fails the first check.
private PROGRAM = <<-CR
  enum Color : UInt8
    Red
  end

  @[Flags]
  enum Perm
    Read
  end

  class Foo
  end

  struct Bar
  end

  record Pt, x : Int32

  class Gen(T)
  end

  def run
    v = Color::Red.value
    n = Color.new(1_u8)
    al = Foo.allocate
  end
  CR

# Shape (owner-independent) => how clear-ls handles it.
private KNOWN = {
  "self.allocate()"          => "gap: Foo.allocate is unknown",
  "self.new(value : <base>)" => "Infer: enum `new` from the base type",
  "value()"                  => "Infer: enum `value` is the base type",
}

private def fileless_shapes : Set(String)
  dir = File.tempname("clear-ls-builtins")
  Dir.mkdir_p(dir)
  File.write(File.join(dir, "program.cr"), PROGRAM + "\n" + ClearLS::Compiler::Exporter.source(nil, fileless: true))
  stdout = IO::Memory.new
  status = Process.run(ENV["CRYSTAL"]? || "crystal", ["build", "--no-codegen", "--no-color", "program.cr"], chdir: dir, output: stdout, error: Process::Redirect::Inherit)
  status.success?.should be_true
  shapes = Set(String).new
  stdout.to_s.each_line do |line|
    f = line.split('\t')
    next unless f[0] == "clear-ls:M" && f.size >= 6
    shapes << (f[2] == "true" ? "self." : "") + f[5].sub(/value : ::\w+/, "value : <base>")
  end
  shapes
ensure
  FileUtils.rm_rf(dir) if dir
end

describe "builtins without a location" do
  it "are the recorded ones, each resolved or a listed gap", tags: "slow" do
    fileless_shapes.should eq KNOWN.keys.to_set

    c = FeatureClient.new({"src/main.cr" => PROGRAM}, real_stdlib: true)
    c.open("src/main.cr")
    c.hover!("src/main.cr", "v = ").should contain "v : UInt8\n"
    c.hover!("src/main.cr", "n = ").should contain "n : Color\n"
    # The listed gap: when `allocate` resolves, move it to the rules.
    c.hover!("src/main.cr", "al = ").should_not contain "al :"
  ensure
    c.try(&.cleanup)
  end
end
