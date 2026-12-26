require "./spec_helper"

# The CLI binary (bin/opal, `make` builds it before specs).
private def cli(args : Array(String)) : {Int32, String, String}
  bin = File.expand_path("../bin/opal", __DIR__)
  stdout, stderr = IO::Memory.new, IO::Memory.new
  st = Process.run(bin, args, output: stdout, error: stderr)
  {st.exit_code, stdout.to_s, stderr.to_s}
end

describe "opal CLI" do
  it "reports user errors in one line without a trace" do
    [
      {["dump-items", "/nonexistent.cr"], "opal: /nonexistent.cr: no such file"},
      {["dump-hir", __FILE__, "abc"], %(opal: dump-hir: LINE must be a number, got "abc")},
      {["dump-hir", __FILE__], "opal: dump-hir: missing LINE"},
      {["dump-cst", __DIR__], "opal: #{__DIR__}: is a directory"},
      {["frob"], "opal: unknown command frob (see --help)"},
      {["--bogus"], "opal: unknown option --bogus (see --help)"},
      {["--log-level", "loud"], "opal: unknown log level loud (trace, debug, info, warn, error)"},
    ].each do |(args, message)|
      code, _, err = cli(args)
      code.should eq 2
      err.lines.should eq [message]
    end
  end
end
