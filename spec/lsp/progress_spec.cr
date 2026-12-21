require "../spec_helper"
require "file_utils"

include ClearLS
include ClearLS::LSP

private class ProgressClient
  getter server : Server
  @out = IO::Memory.new
  @next_id = 0

  def initialize(root : String, *, warmup : Bool = false, compiler : Bool = false)
    @server = Server.new(Transport.new(IO::Memory.new, @out))
    @server.project_factory = ->(r : String) { Workspace::Project.new(r, ["lib"], nil, nil, "x86_64-unknown-linux-gnu") }
    @server.index_workers = 1
    @server.warmup_allowed = warmup
    @server.progress_report_interval = 0.seconds
    @server.progress_create_timeout = 100.milliseconds
    @root = root
    @compiler = compiler
  end

  def init(*, work_done_progress : Bool = true) : Nil
    caps = work_done_progress ? {window: {workDoneProgress: true}} : {} of String => String
    init_opts = {compiler: {enabled: @compiler, debounceMs: 10}, warmup: {enabled: @server.warmup_allowed}}
    request("initialize", {rootUri: VFS.uri_for(@root), capabilities: caps, initializationOptions: init_opts})
    notify("initialized", {} of String => String)
  end

  def request(method : String, params = nil) : JSON::Any
    @next_id += 1
    send({jsonrpc: "2.0", id: @next_id, method: method, params: params})
    messages.reverse.find! { |m| m["id"]?.try(&.as_i64?) == @next_id }
  end

  def notify(method : String, params = nil) : Nil
    send({jsonrpc: "2.0", method: method, params: params})
  end

  def respond(id : String, result = nil, *, error : String? = nil) : Nil
    if err = error
      send({jsonrpc: "2.0", id: id, error: {code: -32603, message: err}})
    else
      send({jsonrpc: "2.0", id: id, result: result})
    end
  end

  def send(msg) : Nil
    @server.dispatch(msg.to_json)
  end

  def messages : Array(JSON::Any)
    transport = Transport.new(IO::Memory.new(@out.to_s), IO::Memory.new)
    result = [] of JSON::Any
    while body = transport.read
      result << JSON.parse(body)
    end
    result
  end

  def progress_messages : Array(JSON::Any)
    messages.select { |m| m["method"]?.try(&.as_s?) == "$/progress" }
  end

  def create_requests : Array(JSON::Any)
    messages.select { |m| m["method"]?.try(&.as_s?) == "window/workDoneProgress/create" }
  end
end

private def with_temp_project(files : Hash(String, String), &)
  dir = File.tempname("clear-ls-progress")
  FileUtils.mkdir_p(dir)
  begin
    files.each do |rel, content|
      path = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe "LSP work-done progress" do
  it "emits no progress messages when client does not advertise window.workDoneProgress" do
    with_temp_project({"src/app.cr" => "class App\nend\n"}) do |dir|
      c = ProgressClient.new(dir)
      c.init(work_done_progress: false)
      c.create_requests.should be_empty
      c.progress_messages.should be_empty
      c.request("shutdown")
    end
  end

  it "emits create, begin, report, and end during initial workspace indexing" do
    with_temp_project({
      "src/a.cr" => "class A\nend\n",
      "src/b.cr" => "class B\nend\n",
    }) do |dir|
      c = ProgressClient.new(dir)
      c.init(work_done_progress: true)

      creates = c.create_requests
      creates.size.should eq 1
      token = creates[0]["params"]["token"].as_s

      prog = c.progress_messages.select { |m| m["params"]["token"].as_s == token }
      kinds = prog.map { |m| m["params"]["value"]["kind"].as_s }
      kinds.first.should eq "begin"
      kinds.last.should eq "end"
      prog.first["params"]["value"]["title"].as_s.should eq "Indexing workspace"
      prog.any? { |m| m["params"]["value"]["message"]?.try(&.as_s?) == "Building DefMap" }.should be_true
      prog.any? { |m| m["params"]["value"]["message"]?.try(&.as_s?).try(&.ends_with?(" files")) }.should be_true

      c.request("shutdown")
    end
  end

  it "reuses client-provided workDoneToken on clearLs/clearCache without sending create" do
    with_temp_project({"src/app.cr" => "class App\nend\n"}) do |dir|
      c = ProgressClient.new(dir)
      c.init(work_done_progress: false)

      res = c.request("clearLs/clearCache", {workDoneToken: "client-tok-1"})
      res["result"]["cleared"].as_bool.should be_true

      c.create_requests.should be_empty
      prog = c.progress_messages.select { |m| m["params"]["token"].as_s == "client-tok-1" }
      prog.first["params"]["value"]["kind"].as_s.should eq "begin"
      prog.last["params"]["value"]["kind"].as_s.should eq "end"

      c.request("shutdown")
    end
  end

  it "emits percentage progress during background warm-up and awaits create response" do
    with_temp_project({
      "shard.yml" => "name: app\nversion: 0.1.0\n",
      "src/a.cr"  => "def a\n  1\nend\n",
      "src/b.cr"  => "def b\n  2\nend\n",
    }) do |dir|
      c = ProgressClient.new(dir, warmup: true)
      c.init(work_done_progress: true)

      # Wait for warm-up to start (after IDLE) and send its create request.
      deadline = Time.instant + 3.seconds
      warmup_req = nil.as(JSON::Any?)
      while Time.instant < deadline
        if req = c.create_requests[1]?
          warmup_req = req
          c.respond(req["id"].as_s)
          break
        end
        sleep 20.milliseconds
      end
      warmup_req.should_not be_nil

      # Wait for warm-up to finish.
      while !c.server.warmup_done && Time.instant < deadline
        sleep 20.milliseconds
      end
      c.server.warmup_done.should be_true

      token = warmup_req.not_nil!["params"]["token"].as_s
      prog = c.progress_messages.select { |m| m["params"]["token"].as_s == token }
      prog.first["params"]["value"]["kind"].as_s.should eq "begin"
      prog.first["params"]["value"]["title"].as_s.should eq "Warming up workspace"
      prog.first["params"]["value"]["percentage"].as_i.should eq 0
      prog.any? { |m| m["params"]["value"]["kind"].as_s == "report" && m["params"]["value"]["percentage"]?.try(&.as_i?) == 50 }.should be_true
      prog.last["params"]["value"]["kind"].as_s.should eq "end"

      c.request("shutdown")
    end
  end

  it "skips progress notifications when client rejects window/workDoneProgress/create" do
    with_temp_project({
      "shard.yml" => "name: app\nversion: 0.1.0\n",
      "src/a.cr"  => "def a\n  1\nend\n",
      "src/b.cr"  => "def b\n  2\nend\n",
      "src/c.cr"  => "def c\n  3\nend\n",
    }) do |dir|
      c = ProgressClient.new(dir, warmup: true)
      c.init(work_done_progress: true)

      deadline = Time.instant + 3.seconds
      warmup_req = nil.as(JSON::Any?)
      while Time.instant < deadline
        if req = c.create_requests[1]?
          warmup_req = req
          c.respond(req["id"].as_s, error: "progress disabled")
          break
        end
        sleep 20.milliseconds
      end
      warmup_req.should_not be_nil

      while !c.server.warmup_done && Time.instant < deadline
        sleep 20.milliseconds
      end
      c.server.warmup_done.should be_true

      # Only indexing + the single rejected warm-up create request; never retried per file.
      c.create_requests.size.should eq 2
      token = warmup_req.not_nil!["params"]["token"].as_s
      c.progress_messages.select { |m| m["params"]["token"].as_s == token }.should be_empty

      c.request("shutdown")
    end
  end

  it "emits a single begin and end for concurrent multi-target compiler checks" do
    with_temp_project({
      "shard.yml" => "name: app\nversion: 0.1.0\ntargets:\n  a:\n    main: src/a.cr\n  b:\n    main: src/b.cr\n",
      "src/a.cr"  => "puts 1\n",
      "src/b.cr"  => "puts 2\n",
    }) do |dir|
      c = ProgressClient.new(dir, compiler: true)
      c.server.settings.apply(JSON.parse(%({"compiler": {"path": "/usr/bin/true", "facts": false}})))
      c.init(work_done_progress: true)

      deadline = Time.instant + 3.seconds
      check_req = nil.as(JSON::Any?)
      while Time.instant < deadline
        if req = c.create_requests[1]?
          check_req = req
          c.respond(req["id"].as_s)
          break
        end
        sleep 10.milliseconds
      end
      check_req.should_not be_nil

      token = check_req.not_nil!["params"]["token"].as_s
      while Time.instant < deadline
        prog = c.progress_messages.select { |m| m["params"]["token"].as_s == token }
        break if prog.any? { |m| m["params"]["value"]["kind"].as_s == "end" }
        sleep 10.milliseconds
      end

      # Only indexing + one aggregated "Checking project" token (no duplicate token created).
      c.create_requests.size.should eq 2
      prog = c.progress_messages.select { |m| m["params"]["token"].as_s == token }
      prog.first["params"]["value"]["kind"].as_s.should eq "begin"
      prog.first["params"]["value"]["title"].as_s.should eq "Checking project"
      prog.last["params"]["value"]["kind"].as_s.should eq "end"

      c.request("shutdown")
    end
  end

  it "does not start progress after shutdown while create is pending" do
    with_temp_project({
      "shard.yml" => "name: app\nversion: 0.1.0\n",
      "src/a.cr"  => "def a\n  1\nend\n",
    }) do |dir|
      c = ProgressClient.new(dir, warmup: true)
      c.init(work_done_progress: true)

      deadline = Time.instant + 3.seconds
      warmup_req = nil.as(JSON::Any?)
      while Time.instant < deadline
        if req = c.create_requests[1]?
          warmup_req = req
          break
        end
        sleep 20.milliseconds
      end
      warmup_req.should_not be_nil

      c.request("shutdown")
      sleep 30.milliseconds

      token = warmup_req.not_nil!["params"]["token"].as_s
      c.progress_messages.select { |m| m["params"]["token"].as_s == token }.should be_empty
    end
  end

  it "emits begin and end for compiler checks via Checker hooks" do
    with_temp_project({
      "shard.yml"  => "name: app\nversion: 0.1.0\ntargets:\n  app:\n    main: src/app.cr\n",
      "src/app.cr" => "puts 1\n",
    }) do |dir|
      c = ProgressClient.new(dir, compiler: true)
      # Point compiler to a fast no-op executable so the test doesn't invoke real crystal build.
      c.server.settings.apply(JSON.parse(%({"compiler": {"path": "/usr/bin/true", "facts": false}})))
      c.init(work_done_progress: true)

      deadline = Time.instant + 3.seconds
      check_req = nil.as(JSON::Any?)
      while Time.instant < deadline
        if req = c.create_requests[1]?
          check_req = req
          c.respond(req["id"].as_s)
          break
        end
        sleep 10.milliseconds
      end
      check_req.should_not be_nil

      token = check_req.not_nil!["params"]["token"].as_s
      while Time.instant < deadline
        prog = c.progress_messages.select { |m| m["params"]["token"].as_s == token }
        break if prog.any? { |m| m["params"]["value"]["kind"].as_s == "end" }
        sleep 10.milliseconds
      end

      prog = c.progress_messages.select { |m| m["params"]["token"].as_s == token }
      prog.first["params"]["value"]["kind"].as_s.should eq "begin"
      prog.first["params"]["value"]["title"].as_s.should eq "Checking project"
      prog.first["params"]["value"]["message"].as_s.should eq "app.cr"
      prog.last["params"]["value"]["kind"].as_s.should eq "end"

      c.request("shutdown")
    end
  end
end
