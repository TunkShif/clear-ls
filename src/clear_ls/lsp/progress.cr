require "./json_rpc"
require "./protocol"

module ClearLS::LSP
  # Active LSP `$/progress` work-done progress token.
  #
  # Reports are throttled (`Server#progress_report_interval`) and deduplicated
  # so tight loops (file indexing, warm-up) do not flood the transport.
  # `#finish` is idempotent and also drained by `Server#end_all_progress` on
  # shutdown.
  class ProgressHandle
    getter token : ProgressToken
    getter? active : Bool = true

    @last_report : Time::Instant? = nil
    @last_message : String?
    @last_percentage : Int32?

    def initialize(@server : Server, @token : ProgressToken, @last_message : String? = nil, @last_percentage : Int32? = nil)
    end

    def report(message : String? = nil, percentage : Int32? = nil, *, force : Bool = false) : Nil
      return unless @active
      pct = percentage.try(&.clamp(0, 100))
      return if message == @last_message && pct == @last_percentage
      if !force && (last = @last_report) && last.elapsed < @server.progress_report_interval
        return
      end
      @last_report = Time.instant
      @last_message = message
      @last_percentage = pct
      @server.send_progress_report(@token, message, pct)
    end

    def finish(message : String? = nil) : Nil
      return unless @active
      @active = false
      @server.send_progress_end(self, message)
    end
  end

  class Server
    PROGRESS_REPORT_INTERVAL = 150.milliseconds
    PROGRESS_CREATE_TIMEOUT  = 200.milliseconds

    property progress_report_interval : Time::Span = PROGRESS_REPORT_INTERVAL
    property progress_create_timeout : Time::Span = PROGRESS_CREATE_TIMEOUT

    @progress_seq = 0
    @active_progress = [] of ProgressHandle

    def progress_supported? : Bool
      @client_capabilities.dig?("window", "workDoneProgress").try(&.as_bool?) || false
    end

    private def progress_token(raw : JSON::Any?) : ProgressToken?
      case v = raw.try(&.raw)
      when String then v
      when Int64  then v
      else             nil
      end
    end

    # Starts a work-done progress token and emits `$/progress` `begin`.
    #
    # When *token* is nil (server-initiated), sends `window/workDoneProgress/create`
    # first; with *await_create*, waits for the client response (up to
    # `#progress_create_timeout`) and returns nil if the client rejects it.
    # When *token* is given (client-provided `workDoneToken`), emits `begin`
    # directly without calling `create`.
    private def start_progress(
      title : String,
      message : String? = nil,
      percentage : Int32? = nil,
      *,
      token : ProgressToken? = nil,
      await_create : Bool = false,
    ) : ProgressHandle?
      return nil unless @state.initialized?

      tok = token
      if tok.nil?
        return nil unless progress_supported?
        @progress_seq += 1
        tok = "clear-ls/progress-#{@progress_seq}"
        req_id = "clear-ls-progress-#{@progress_seq}"
        req = JsonRpc.request(req_id, "window/workDoneProgress/create", WorkDoneProgressCreateParams.new(tok))
        if await_create
          ch = Channel(Bool).new(1)
          @pending_requests[req_id] = ch
          @transport.write(req)
          ok = true
          select
          when accepted = ch.receive
            ok = accepted
          when timeout(@progress_create_timeout)
            @pending_requests.delete(req_id)
          end
          return nil unless ok && @state.initialized?
        else
          @transport.write(req)
        end
      end

      pct = percentage.try(&.clamp(0, 100))
      handle = ProgressHandle.new(self, tok, message, pct)
      @active_progress << handle
      send_progress_begin(tok, title, message, pct)
      handle
    end

    private def end_all_progress : Nil
      @pending_requests.each_value do |ch|
        select
        when ch.send(false)
        else
        end
      end
      @pending_requests.clear
      @active_progress.dup.each(&.finish)
      @active_progress.clear
    end

    protected def send_progress_begin(token : ProgressToken, title : String, message : String?, percentage : Int32?) : Nil
      params = ProgressParams.new(token, WorkDoneProgressBegin.new(title, message, percentage))
      @transport.write(JsonRpc.notification("$/progress", params))
    end

    protected def send_progress_report(token : ProgressToken, message : String?, percentage : Int32?) : Nil
      params = ProgressParams.new(token, WorkDoneProgressReport.new(message, percentage))
      @transport.write(JsonRpc.notification("$/progress", params))
    end

    protected def send_progress_end(handle : ProgressHandle, message : String?) : Nil
      @active_progress.delete(handle)
      params = ProgressParams.new(handle.token, WorkDoneProgressEnd.new(message))
      @transport.write(JsonRpc.notification("$/progress", params))
    end
  end
end
