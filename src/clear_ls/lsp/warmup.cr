require "./server"
require "../ide/references"
require "../base/cooperative"

module ClearLS::LSP
  # Background warm-up: infers every body of the project's
  # workspace files once, so the summary caches a references search needs
  # are filled before the first search.
  #
  # Runs on its own fiber after indexing, one body per step. It only
  # works while the server is idle: each step waits until no request or
  # notification arrived for `IDLE`, and no job is running. Any message
  # pushes the next step back. A declaration change (new DefMaps, so the
  # typings it filled are gone) restarts it from the first file.
  #
  # A body is computed in slices of `SLICE`: the work is armed with
  # `Cooperative` and aborted when the slice is spent, then resumed after
  # yielding to the dispatcher. Summaries computed before the abort stay
  # cached, so each slice makes progress and a body that needs seconds of
  # inference no longer freezes `completion` and `hover` for that long.
  #
  # Setting `warmup.enabled` (and `Server#warmup_allowed`).
  class Server
    IDLE = 300.milliseconds
    # Wall time one body may spend before it gives the thread back.
    SLICE = 100.milliseconds
    # Slices one body may take before warm-up leaves it for the next round
    # (a body that never fits is skipped rather than retried forever).
    MAX_SLICES = 200

    private def warmup_enabled? : Bool
      @warmup_allowed && @settings.bool("warmup.enabled")
    end

    getter warmup_done = false
    getter warmup_bodies = 0
    # Bodies aborted by a slice boundary (resumed later).
    getter warmup_yields = 0
    property warmup_slice : Time::Span = SLICE
    property warmup_max_slices : Int32 = MAX_SLICES
    property warmup_interval : Int32 = Cooperative::INTERVAL
    @last_activity = Time.instant
    @warmup_generation = 0

    # Called for every incoming message.
    private def touch_activity : Nil
      @last_activity = Time.instant
    end

    private def warmup_restart : Nil
      return unless warmup_enabled? && !@indexes.empty?
      @warmup_generation += 1
      @warmup_done = false
      start_warmup
    end

    private def start_warmup : Nil
      return unless warmup_enabled?
      gen = @warmup_generation
      spawn(name: "clear-ls-warmup") do
        begin
          warmup(gen)
        rescue ex
          Log.error(exception: ex) { "warm-up failed" }
        end
      end
    end

    private def warmup(gen : Int32) : Nil
      started = Time.instant
      busy = Time::Span.zero
      files = warmup_files
      bodies = 0
      progress : ProgressHandle? = nil
      progress_started = false
      begin
        files.each_with_index do |path, file_idx|
          return unless warmup_wait(gen)
          if !progress_started
            progress_started = true
            progress = start_progress("Warming up workspace", "0/#{files.size} files", 0, await_create: true)
            return unless gen == @warmup_generation && @state.initialized?
          else
            progress.try &.report("#{file_idx}/#{files.size} files", (file_idx * 100) // files.size)
          end
          uri = VFS.uri_for(path)
          # Parse closed files transiently using VFS's stable disk revision so
          # warm-up fills CallFacts and Summaries without pinning every
          # workspace Syntax::Tree in VFS#@disk.
          opened_state = @vfs.file?(uri)
          state = opened_state || @vfs.read_transient(uri) || next
          begin
            # Own bodies, dropped after the file: the server's body cache would
            # keep every file's HIR (~120 MB on Marten); a search re-lowers the
            # bodies it needs (lowering is cheap, inference is what's cached).
            file_bodies = IDE::Bodies.new(state)
            idx = index_for(state.id)
            typing = begin
              Cooperative.hook = -> {
                raise Cooperative::Abort.new if gen != @warmup_generation || !@state.initialized?
                Fiber.yield
                raise Cooperative::Abort.new if gen != @warmup_generation || !@state.initialized?
              }
              with_index(idx) { typing(state) }
            rescue Cooperative::Abort
              return
            ensure
              Cooperative.disarm
            end
            # The file body as nil: offset 0 may be inside a leading def.
            starts = [nil] of UInt32?
            state.tree.walk_code { |n| starts << n.start_byte + 1 if n.kind.method_def?; true }
            complete = true
            starts.each do |s|
              return unless warmup_wait(gen)
              if @vfs.revision_of(state.id) != state.revision
                complete = false
                break
              end
              t = Time.instant
              case warmup_body(gen, idx, typing, state, file_bodies, s)
              when .stale? then return
              when .incomplete?
                # The body used every slice; leave the file un-marked so
                # `References` still inspects it instead of trusting partial facts.
                complete = false
              when .done?
                busy += t.elapsed
                bodies += 1
              end
            end
            if complete && @vfs.revision_of(state.id) == state.revision
              typing.mark_call_facts_complete(state.id, state.revision)
            end
          ensure
            state.tree.dispose unless opened_state
          end
        end
        @warmup_bodies = bodies
        @warmup_done = true
        ClearLS::Memory.trim
        Log.info { "warm-up: #{bodies} bodies in #{files.size} files, #{busy.total_milliseconds.round}ms busy, #{(Time.instant - started).total_milliseconds.round}ms total" }
      ensure
        progress.try(&.finish)
      end
    end

    # What one call to `#warmup_body` did.
    private enum BodyStep
      Done       # the body's call facts are cached
      Incomplete # it used `MAX_SLICES`; the next round tries it again
      Stale      # the warm-up was restarted or the server is stopping
    end

    # Computes one body's call facts in slices of `SLICE`, giving the
    # dispatcher a turn between them. An aborted slice leaves the `Typing`
    # consistent (`Summaries#compute` unwinds its stack) and keeps the
    # summaries it did compute, so each slice gets further.
    private def warmup_body(gen : Int32, idx : Workspace::Index, typing : IDE::Typing,
                            state : FileState, bodies : IDE::Bodies, offset : UInt32?) : BodyStep
      slices = 0
      loop do
        Cooperative.arm(@warmup_slice, interval: @warmup_interval) { gen != @warmup_generation || !@state.initialized? }
        begin
          # Call facts only (what a search reads), not the whole Infer:
          # keeping every body's would cost ~460 MB on Marten.
          with_index(idx) do
            offset ? typing.call_facts(state, bodies, offset) : typing.body_call_facts(state, bodies.file_body)
          end
          return BodyStep::Done
        rescue Cooperative::Abort
          @warmup_yields += 1
          slices += 1
          return BodyStep::Incomplete if slices >= @warmup_max_slices
          # Let the dispatcher serve whatever was queued, then carry on with
          # this body (its summaries so far stay cached).
          Fiber.yield
          return BodyStep::Stale unless gen == @warmup_generation && @state.initialized?
        ensure
          Cooperative.disarm
        end
      end
    end

    # Workspace source files in the project view and grouped spec views
    # (excludes stdlib/shards and standalone loose files).
    private def warmup_files : Array(String)
      files = Set(String).new
      @indexes.each do |idx|
        idx.warmup_files.each { |p| files << p }
      end
      files.to_a.sort!
    end

    # Waits until the server is idle; false when the warm-up is stale
    # (restarted, or the server is stopping).
    private def warmup_wait(gen : Int32) : Bool
      loop do
        return false unless gen == @warmup_generation && @state.initialized?
        idle = Time.instant - @last_activity
        if idle >= IDLE && @jobs.empty?
          Fiber.yield
          return gen == @warmup_generation && @state.initialized?
        end
        sleep(idle >= IDLE ? 50.milliseconds : IDLE - idle)
      end
    end
  end
end
