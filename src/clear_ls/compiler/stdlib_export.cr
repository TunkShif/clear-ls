require "file_utils"
require "./job"
require "./exporter"
require "../workspace/compiler_facts"

module ClearLS::Compiler
  # Compiler facts of the stdlib itself: methods that stdlib macros
  # generate (`Enum#to_i8`, the `primitives.cr` operators,
  # `HTTP::Client.get`), which the per-check exporter leaves out (they are
  # located outside the project).
  #
  # One stdlib-only program (`Exporter.stdlib_program`) gives the same
  # facts for every project on one Crystal version and target, so it runs
  # once and the result is cached in the global layer. It is compiled in
  # a temporary directory with `CRYSTAL_PATH` set to the stdlib, so no
  # project `lib/` shadows a stdlib name. If the whole stdlib does not
  # compile, the prelude alone is tried. Only facts that source items
  # don't already give are kept (`CompilerFacts.gaps`).
  class StdlibExport
    getter crystal : String
    getter stdlib_dir : String
    # True when the last `#run` fell back to the prelude.
    getter? prelude_only = false
    @job : Job? = nil
    @cancelled = false

    def initialize(@crystal : String, @stdlib_dir : String, @timeout : Time::Span = 300.seconds)
    end

    # Waits for the compiles (yields the fiber). Nil when neither program
    # compiled or the run was cancelled.
    def run : Workspace::CompilerFacts?
      {false, true}.each do |prelude_only|
        return nil if @cancelled
        facts = compile(prelude_only) || next
        @prelude_only = prelude_only
        return facts
      end
      nil
    end

    # The gaps among the facts in the exporter's *stdout*; nil when the
    # output is incomplete.
    private def facts_of(stdout : String) : Workspace::CompilerFacts?
      parsed = Exporter::Facts.parse(stdout)
      methods = parsed.methods || return nil
      ivars = parsed.ivars || return nil
      gaps = Workspace::CompilerFacts.gaps(methods, ->(path : String) { File.read(path) if File.file?(path) })
      Workspace::CompilerFacts.snapshot(gaps, ivars).prepare
    rescue ex
      Log.error(exception: ex) { "stdlib facts: cannot read the export" }
      nil
    end

    def cancel : Nil
      @cancelled = true
      @job.try(&.cancel)
    end

    private def compile(prelude_only : Bool) : Workspace::CompilerFacts?
      dir = File.tempname("clear-ls-stdlib-facts")
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "program.cr"), Exporter.stdlib_program(@stdlib_dir, prelude_only))
      job = @job = Job.new(@crystal, ["build", "--no-codegen", "--no-color", "program.cr"],
        chdir: dir, env: {"CRYSTAL_PATH" => @stdlib_dir}, timeout: @timeout)
      result = job.wait
      return nil if @cancelled
      unless result.success?
        Log.warn { "stdlib facts: #{prelude_only ? "prelude" : "stdlib"} program failed (exit #{result.exit_code.inspect}#{result.timed_out ? ", timed out" : ""}): #{result.launch_error || result.stderr.lines.last?}" }
        return nil
      end
      # Parsing and lowering ~270 files takes ~1.6 s: on a thread of its
      # own, not the one that answers requests.
      done = Channel(Workspace::CompilerFacts?).new(1)
      Fiber::ExecutionContext::Isolated.new("clear-ls-stdlib-facts") { done.send(facts_of(result.stdout)) }
      facts = done.receive
      Log.info { "stdlib facts: #{facts.methods.size} methods, #{facts.ivars.size} ivars#{prelude_only ? " (prelude only)" : ""}; compiled in #{result.elapsed.total_seconds.round(2)}s" } if facts
      facts
    ensure
      FileUtils.rm_rf(dir) if dir
    end
  end
end
