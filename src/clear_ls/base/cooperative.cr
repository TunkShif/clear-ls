module ClearLS
  # Cooperative checkpoints for long work on the single LSP thread.
  #
  # Fibers only switch at yield points, and inference and summary
  # computation are tight loops that can run for seconds on one body
  # (`src/clear_ls/macros/interpreter.cr` takes ~11 s). Background warm-up
  # runs them, so it has to give the thread back regularly.
  #
  # It cannot do that by yielding inside a body: the body's state
  # (`Summaries#@stack`, `@frames`, and the `Typing` it writes) is shared,
  # and a request served while the body is suspended would corrupt it. So a
  # checkpoint *aborts* the body instead, and the warm-up retries it later.
  # Progress is not lost: summaries computed before the abort stay cached,
  # so a retry resumes where the last one stopped.
  #
  # A hook belongs to the fiber that armed it: interactive inference pays
  # one counter bump per checkpoint and nothing else.
  module Cooperative
    # Raised from a checkpoint inside background work. Carries no state:
    # the caller aborts the body and retries.
    class Abort < Exception
      def initialize
        super("background work out of budget")
      end
    end

    # Checkpoints between hook calls: one call per this many, a few
    # milliseconds of inference on a big body.
    INTERVAL = 256

    @@hook : Proc(Nil)? = nil
    @@owner : Fiber? = nil
    @@count = 0
    @@interval = INTERVAL

    # Arms a hook for the current fiber; `nil` disarms.
    def self.hook=(hook : Proc(Nil)?) : Nil
      @@count = 0
      @@interval = INTERVAL
      @@hook = hook
      @@owner = hook ? Fiber.current : nil
    end

    # Aborts the current fiber's work after *budget*, checked at the next
    # checkpoint. Also aborts when *stop* returns true (the work is stale).
    # *interval* is for specs that need the hook on the first checkpoint.
    def self.arm(budget : Time::Span, interval : Int32 = INTERVAL, &stop : -> Bool) : Nil
      deadline = Time.instant + budget
      self.hook = -> {
        raise Abort.new if Time.instant > deadline || stop.call
      }
      @@interval = interval
    end

    # Disarms only the current fiber's hook: a warm-up fiber winding down
    # must not clear the hook of the fiber that replaced it.
    def self.disarm : Nil
      self.hook = nil if owned_by_current?
    end

    private def self.owned_by_current? : Bool
      owner = @@owner
      !owner.nil? && owner.same?(Fiber.current)
    end

    # Whether the current fiber is the one the hook belongs to.
    def self.relevant? : Bool
      !@@hook.nil? && owned_by_current?
    end

    # Calls the hook every `@@interval`th checkpoint of its own fiber.
    def self.checkpoint : Nil
      return unless relevant?
      @@count += 1
      return if @@count < @@interval
      @@count = 0
      @@hook.not_nil!.call
    end

    # Calls the hook immediately for its own fiber (for callers that already
    # throttle checkpoints by wall-clock time, such as `DefMapBuilder`).
    def self.checkpoint_now : Nil
      return unless relevant?
      @@count = 0
      @@hook.not_nil!.call
    end
  end
end
