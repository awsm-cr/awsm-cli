require "../spec_helper"
require "http/server"

# A command that succeeds if the host tells it a working directory.
private CWD = <<-WAT
  ;; A comment before the (component is fine.
  (component
    (import "wasi:cli/environment@0.2.0" (instance $environment
      (export "initial-cwd" (func (result (option string))))))
    (core module $memory
      (memory (export "memory") 1)
      (func (export "realloc") (param i32 i32 i32 i32) (result i32) i32.const 64))
    (core instance $memory (instantiate $memory))
    (core func $cwd (canon lower (func $environment "initial-cwd")
      (memory (core memory $memory "memory")) (realloc (core func $memory "realloc"))))
    (core module $program
      (import "" "memory" (memory 1))
      (import "" "cwd" (func (param i32)))
      (func (export "run") (result i32)
        i32.const 0
        call 0
        i32.const 0
        i32.load8_u
        i32.eqz))
    (core instance $program (instantiate $program (with "" (instance
      (export "memory" (memory $memory "memory")) (export "cwd" (func $cwd))))))
    (func $run (result (result)) (canon lift (core func $program "run")))
    (instance $command (export "run" (func $run)))
    (export "wasi:cli/run@0.2.0" (instance $command)))
  WAT

# A command that traps.
private TRAP = <<-WAT
  (component
    (core module $program (func (export "run") (result i32) call 1) (func (result i32) unreachable))
    (core instance $program (instantiate $program))
    (func $run (result (result)) (canon lift (core func $program "run")))
    (instance $command (export "run" (func $run)))
    (export "wasi:cli/run@0.3.0" (instance $command)))
  WAT

# A command that waits for a thread of its own.
private THREADS = <<-WAT
  (component
    (core type $start (shared (func (param i32))))
    (core module $libc (memory (export "memory") 1 1 shared))
    (core instance $libc (instantiate $libc))
    (core func $spawn (canon thread.spawn-ref shared $start))
    (core func $parallelism (canon thread.available-parallelism))
    (core module $program
      (type $start (shared (func (param i32))))
      (import "libc" "memory" (memory 1 1 shared))
      (import "" "spawn" (func $spawn (type $spawn)))
      (type $spawn (shared (func (param (ref null $start) i32) (result i32))))
      (import "" "parallelism" (func $parallelism (result i32)))
      (elem declare (ref null (shared func)) (ref.func $answer))
      (func $answer (type $start)
        (i32.atomic.store (i32.const 0) (local.get 0))
        (drop (memory.atomic.notify (i32.const 0) (i32.const -1))))
      (func (export "run") (result i32)
        (drop (call $spawn (ref.func $answer) (i32.const 42)))
        (drop (memory.atomic.wait32 (i32.const 0) (i32.const 0) (i64.const -1)))
        (i32.eqz (i32.and
          (i32.eq (i32.atomic.load (i32.const 0)) (i32.const 42))
          (i32.ge_s (call $parallelism) (i32.const 1))))))
    (core instance $program (instantiate $program (with "libc" (instance $libc)) (with "" (instance
      (export "spawn" (func $spawn)) (export "parallelism" (func $parallelism))))))
    (func $run (result (result)) (canon lift (core func $program "run")))
    (instance $command (export "run" (func $run)))
    (export "wasi:cli/run@0.3.0" (instance $command)))
  WAT

# A service that passes requests on.
private SERVICE = <<-WAT
  (component
    (import "wasi:http/types@0.3.0" (instance $types
      (type $error' (variant (case "HTTP-request-denied") (case "internal-error" (option string))))
      (export "error-code" (type $error (eq $error')))
      (export "request" (type $request (sub resource)))
      (export "response" (type $response (sub resource)))))
    (alias export $types "error-code" (type $error))
    (alias export $types "request" (type $request))
    (alias export $types "response" (type $response))
    (import "wasi:http/handler@0.3.0" (instance $handler
      (alias outer 1 $error (type $outer-error))
      (export "error-code" (type $error (eq $outer-error)))
      (alias outer 1 $request (type $outer-request))
      (export "request" (type $request (eq $outer-request)))
      (alias outer 1 $response (type $outer-response))
      (export "response" (type $response (eq $outer-response)))
      (export "handle" (func async (param "request" (own $request)) (result (result (own $response) (error $error)))))))
    (export "wasi:http/handler@0.3.0" (instance $handler)))
  WAT

# A filter that forwards every request and sets the status of the response. "STATUS"
# stands for it.
private FILTER = <<-WAT
  (component
    (import "wasi:http/types@0.3.0" (instance $types
      (type $error' (variant (case "internal-error" (option string))))
      (export "error-code" (type $error (eq $error')))
      (export "request" (type $request (sub resource)))
      (export "response" (type $response (sub resource)))
      (type $action' (variant (case "forward" (own $request)) (case "respond" (own $response))))
      (export "filter-action" (type $action (eq $action')))
      (export "[method]response.set-status-code" (func (param "self" (borrow $response)) (param "status-code" u16) (result (result))))))
    (alias export $types "request" (type $request))
    (alias export $types "response" (type $response))
    (alias export $types "error-code" (type $error))
    (alias export $types "filter-action" (type $action))
    (core func $set-status (canon lower (func $types "[method]response.set-status-code")))
    (core module $program
      (import "" "set-status" (func $set-status (param i32 i32) (result i32)))
      (memory (export "memory") 1)
      (func (export "handle-request") (param i32) (result i32)
        (i32.store (i32.const 8) (local.get 0))
        (i32.const 0))
      (func (export "handle-response") (param i32) (result i32)
        (drop (call $set-status (local.get 0) (i32.const STATUS)))
        (i32.store (i32.const 4) (local.get 0))
        (i32.const 0)))
    (core instance $program (instantiate $program (with "" (instance (export "set-status" (func $set-status))))))
    (alias core export $program "memory" (core memory $m))
    (type $on-request (func async (param "req" (own $request)) (result (result $action (error $error)))))
    (type $on-response (func async (param "resp" (own $response)) (result (result (own $response) (error $error)))))
    (func $on-request (type $on-request) (canon lift (core func $program "handle-request") (memory $m)))
    (func $on-response (type $on-response) (canon lift (core func $program "handle-response") (memory $m)))
    (instance $filter (export "handle-request" (func $on-request)) (export "handle-response" (func $on-response)))
    (export "wasi:http/filter-handler@0.3.0" (instance $filter)))
  WAT

private def with_file(text : String, & : String ->) : Nil
  with_directory do |directory|
    path = File.join(directory, "component.wat")
    File.write(path, text)
    yield path
  end
end

# Yields the address of `awsm serve`, and what it prints until it is stopped.
private def serve(*args : String, & : String ->) : String
  serve(args.to_a) { |address| yield address }
end

private def serve(args : Array(String), & : String ->) : String
  reader, writer = IO.pipe
  exit_code = Channel(Int32).new
  spawn do
    code = Awsm::CLI.new(IO::Memory.new, writer, IO::Memory.new).run(["serve", "--addr", "127.0.0.1:0", *args])
    writer.close
    exit_code.send(code)
  end
  address = reader.gets.to_s.lchop("Serving on ")
  begin
    yield address
  ensure
    Process.signal(Signal::TERM, Process.pid)
    exit_code.receive.should eq 0
  end
  reader.gets_to_end
end

describe "awsm run with components" do
  it "runs text and binary, and returns the exit code" do
    with_file(CWD) do |path|
      awsm("run", path).should eq Outcome.new(1, "", "")
      awsm("run", "--cwd", "/work", path).should eq Outcome.new(0, "", "")
      awsm("assemble", path).code.should eq 0
      awsm("run", "--cwd", "/work", path.sub(".wat", ".wasm")).code.should eq 0
    end
  end

  it "refuses options that components have no use for" do
    with_file(CWD) do |path|
      awsm("run", "--invoke", "run", path).error.should contain "--invoke only works with core modules"
      awsm("run", "--tcp-listen", "127.0.0.1:0", path).error.should contain "--tcp-listen only works with core modules"
    end
  end

  it "shows where a trap happened" do
    with_file(TRAP) do |path|
      result = awsm("run", path)
      result.code.should eq 134
      result.error.should match /\AError: wasm trap: unreachable\n  at func\[1\] \(0x[0-9a-f]+\)\n  at run \(0x[0-9a-f]+\)\n\z/
    end
  end
end

describe "awsm commands with components" do
  it "convert, check and list them" do
    with_file(TRAP) do |path|
      binary = path.sub(".wat", ".wasm")
      awsm("assemble", path).should eq Outcome.new(0, "Wrote #{binary} (#{File.size(binary)} bytes)\n", "")
      text = awsm("disassemble", binary, "-o", "-").output
      text.should contain %[(export (;1;) "wasi:cli/run@0.3.0" (instance 0))]
      File.write(path, text)
      awsm("assemble", path, "-o", "-").output.to_slice.should eq File.read(binary).to_slice
      awsm("compile", path, "-o", "-").output.to_slice.should eq File.read(binary).to_slice
      {path, binary}.each do |file|
        awsm("validate", file).code.should eq 0
        awsm("inspect", file).output.should eq "component\nimports: 0\nexports: 1\n  wasi:cli/run@0.3.0: instance\n"
        awsm("parse-component", file).output.should contain "core modules: 1\n"
        awsm("component-new", file).error.should contain "is a component, not a core module"
      end
    end
    with_module("(module)") do |path|
      awsm("parse-component", path).error.should contain "is a core module, not a component"
    end
  end
end

describe "awsm --shared-everything" do
  it "allows the proposal in components" do
    with_file(THREADS) do |path|
      requires = "require the shared-everything-threads proposal"
      awsm("run", path).error.should contain requires
      awsm("run", "--shared-everything", path).should eq Outcome.new(0, "", "")
      awsm("validate", path).error.should contain requires
      awsm("validate", "--shared-everything", path).code.should eq 0
      awsm("compile", path, "-o", "-").error.should contain requires
      awsm("compile", "--shared-everything", path, "-o", "-").output.to_slice.should eq awsm("assemble", path, "-o", "-").output.to_slice
    end
  end

  it "allows it in core modules" do
    with_module(%[(module (global $g (shared mut i32) (i32.const 40)) (func (export "f") (result i32)
      (drop (global.atomic.rmw.add seqcst $g (i32.const 2))) (global.atomic.get seqcst $g)))]) do |path|
      awsm("run", "--invoke", "f", path).code.should eq 1
      awsm("run", "--shared-everything", "--invoke", "f", path).output.should eq "42\n"
      awsm("validate", "--shared-everything", path).code.should eq 0
    end
  end
end

describe "awsm serve" do
  it "answers requests until it is told to stop" do
    with_file(SERVICE) do |path|
      # The component may not send any requests, and the client must not learn why it failed.
      printed = serve(path) do |address|
        2.times { HTTP::Client.get(address).status_code.should eq 500 }
      end
      # Tells a lost logger from lost output.
      log = Awsm::WASI::HTTP::Server::Log
      {log.level, log.backend.class, Log.for(log.source).same?(log)}.should eq({Log::Severity::Warn, Log::IOBackend, true})
      printed.should contain "request failed"
      printed.should contain "RequestDenied"
    end
  end

  it "has limits that can be changed or switched off" do
    with_file(SERVICE) do |path|
      {["--timeout", "none", "--max-total-memory", "none", "--min-rate", "none", "--max-connections", "1"],
       ["--timeout", "60", "--max-total-memory", "64", "--min-rate", "1"]}.each do |options|
        serve([*options, path]) { |address| HTTP::Client.get(address).status_code.should eq 500 }.should contain "RequestDenied"
      end
    end
  end

  it "logs where the options say" do
    with_file(SERVICE) do |path|
      2.times do |index|
        file = "#{path}.#{index}.log"
        printed = serve("--log-file", file, path) do |address|
          HTTP::Client.get(address).status_code.should eq 500
        end
        printed.should contain "request failed"
        File.read(file).should contain "request failed"
      end
      serve("-vv", path) { |address| HTTP::Client.get(address) }.should contain "request failed"
      result = awsm("run", "-vvv", "#{path}.missing")
      result.error.should contain "awsm.cli: failed"
    end
  end

  it "lets a component send requests to the hosts it may reach" do
    upstream = HTTP::Server.new { |context| context.response.print "from #{context.request.headers["host"]}" }
    host = upstream.bind_tcp("127.0.0.1", 0)
    spawn { upstream.listen }
    begin
      with_file(SERVICE) do |path|
        serve("--allow-http-host", "127.0.0.1", path) do |address|
          HTTP::Client.get(address, HTTP::Headers{"Host" => host.to_s}).status_code.should eq 500
        end
        serve("--allow-http-host", "127.0.0.1", "--allow-private-network", path) do |address|
          HTTP::Client.get(address, HTTP::Headers{"Host" => host.to_s}).body.should eq "from #{host}"
        end
      end
    ensure
      upstream.close
    end
  end

  it "passes messages through filters, the first one outermost" do
    upstream = HTTP::Server.new(&.response.print("content"))
    host = upstream.bind_tcp("127.0.0.1", 0)
    spawn { upstream.listen }
    begin
      with_file(SERVICE) do |service|
        with_file(FILTER.sub("STATUS", "201")) do |outer|
          with_file(FILTER.sub("STATUS", "202")) do |inner|
            serve("--allow-http", "--allow-private-network", "--filter", outer, "--filter", inner, service) do |address|
              response = HTTP::Client.get(address, HTTP::Headers{"Host" => host.to_s})
              {response.status_code, response.body}.should eq({201, "content"})
            end
          end
        end
      end
    ensure
      upstream.close
    end
  end

  it "stops components that take too long" do
    silent = TCPServer.new("127.0.0.1", 0)
    begin
      with_file(SERVICE) do |path|
        printed = serve("--allow-http", "--allow-private-network", "--timeout", "0.05", path) do |address|
          started = Time.instant
          HTTP::Client.get(address, HTTP::Headers{"Host" => silent.local_address.to_s}).status_code.should eq 500
          (Time.instant - started).should be < 5.seconds
        end
        printed.should contain "took longer than"
      end
    ensure
      silent.close
    end
  end

  it "refuses core modules and bad addresses" do
    with_module("(module)") do |path|
      awsm("serve", path).should eq Outcome.new(1, "", "Error: only components can serve HTTP\n")
      awsm("serve", "--addr", "nowhere", path).code.should eq 2
      with_file(SERVICE) do |service|
        awsm("serve", "--filter", path, service).error.should eq "Error: only components can serve HTTP\n"
      end
    end
  end
end
