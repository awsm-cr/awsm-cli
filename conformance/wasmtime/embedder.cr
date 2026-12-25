# Plays the part that Rust code has in wasmtime's tests: hosts programs that expect
# more of an embedder than `awsm run` and `awsm serve` offer. Uses nothing but the
# public API of awsm.
#
#   embedder PROGRAM DIRECTORY COMPONENT...
#
# The first component is the program, the others are what it is composed with. The
# directory is empty.
#
# Exits with 0 if the program did what wasmtime's test demands.
require "awsm"
require "awsm-compose"
require "compress/deflate"

module Embedder
  extend self

  alias WASI = Awsm::WASI
  alias HTTP = Awsm::WASI::HTTP
  alias Component = Awsm::Component
  alias V = Awsm::Component::V
  alias Value = Awsm::Component::Value

  PROGRAMS = {} of String => Proc(Awsm::Engine, Component::CompiledComponent, String, Array(Bytes), Nil)

  def program(name : String, &block : Awsm::Engine, Component::CompiledComponent, String, Array(Bytes) ->) : Nil
    PROGRAMS[name] = block
  end

  def expect(what : String, found, wanted) : Nil
    raise "#{what}: #{found.inspect} instead of #{wanted.inspect}" unless found == wanted
  end

  # A configuration that shows what the guest prints.
  def new_config : WASI::Config
    WASI::Config.new.tap do |config|
      config.stdout = STDOUT
      config.stderr = STDERR
    end
  end

  # Runs a command, which has to succeed.
  def run(engine : Awsm::Engine, component, config = new_config, client : HTTP::Client? = nil) : Nil
    expect("exit code", engine.run_component(component, config, client), 0)
  end

  # Yields an instance with a store of its own.
  def instantiate(engine : Awsm::Engine, component, config = new_config, & : Component::Instance, WASI::Host ->) : Nil
    store = Component::Store.new
    host = store.attach(WASI::Host.new(config))
    store.attach(HTTP::Access.new)
    begin
      yield engine.component_linker.instantiate(store, component), host
    ensure
      host.close
      store.close
    end
  end

  # Answers the requests of guests in place of a network.
  class Backend < HTTP::Client
    def initialize(&@answer : HTTP::Request -> HTTP::Response)
      super(HTTP::Policy.new(["*"]), VSock::TCP.memory)
    end

    def send(request : HTTP::Request) : HTTP::Response
      @answer.call(request).tap { request.transmission.finish }
    end
  end

  # An HTTP server in memory, and a client that finds it at this address.
  ADDRESS = "93.184.216.34"

  def serve(&block : HTTP::Request -> HTTP::Response) : VSock::TCP::Network
    VSock::TCP.memory.tap do |network|
      server = HTTP::Server.new(network.server.new(ADDRESS, 80), &block)
      spawn { server.listen }
    end
  end

  # What the host calls a component for

  program "p2_cli_invoke_async" do |engine, component|
    instantiate(engine, component) do |instance|
      expect("answer", instance.call("echo#echo", "hello?"), "hello?")
    end
  end

  program "p2_api_reactor" do |engine, component|
    settings = new_config
    settings.env["GOOD_DOG"] = "gussie"
    instantiate(engine, component, settings) do |instance, host|
      expect("add-strings", instance.call("add-strings", V.list(["hello", "$GOOD_DOG"])), 2)
      expect("get-strings", instance.call("get-strings"), V.list(["hello", "gussie"]))
      output = IO::Memory.new
      expect("write-strings-to", instance.call("write-strings-to", WASI::Preview2.output_stream(host, output)), V.ok)
      expect("output", output.to_s, "hellogussie")

      time = ->(seconds : UInt64, nanoseconds : UInt32) { V.some(V.record({"seconds" => seconds, "nanoseconds" => nanoseconds} of String => Value)) }
      stat = V.record({
        "type"                        => V.enum("unknown"),
        "link-count"                  => 0_u64,
        "size"                        => 0_u64,
        "data-access-timestamp"       => time.call(45_u64, 123_u32),
        "data-modification-timestamp" => time.call(10_u64, 789_u32),
        "status-change-timestamp"     => time.call(1_u64, 0_u32),
      } of String => Value)
      expect("pass-an-imported-record", instance.call("pass-an-imported-record", stat),
        "DescriptorStat { type: DescriptorType::Unknown, link-count: 0, size: 0, " \
        "data-access-timestamp: Some(Datetime { seconds: 45, nanoseconds: 123 }), " \
        "data-modification-timestamp: Some(Datetime { seconds: 10, nanoseconds: 789 }), " \
        "status-change-timestamp: Some(Datetime { seconds: 1, nanoseconds: 0 }) }")
    end
  end

  # What a host configures

  program "p2_api_time" do |engine, component|
    now = Time::Span.zero
    settings = new_config
    settings.wall_clock = -> { Time.unix(1_431_648_000) + 100.nanoseconds }
    settings.monotonic_clock = -> { now.tap { now += 42.seconds } }
    # The program checks that it gets exactly this time.
    settings.clock_resolution = 1.nanosecond
    run(engine, component, settings)
  end

  # A filter decides which addresses a socket can send to.
  program "p3_sockets_udp_send_race" do |engine, component|
    network = VSock::UDP.system
    allowed, forbidden = Array.new(2) do
      network.socket.new.tap do |socket|
        socket.bind("127.0.0.1", 0)
        socket.read_timeout = 0.2.seconds
      end
    end
    ports = [allowed, forbidden].map(&.local_address.not_nil!.port)
    settings = new_config
    settings.env["ALLOWED_PORT"], settings.env["FORBIDDEN_PORT"] = ports.map(&.to_s)
    settings.udp = VSock::UDP::Network.new(VSock::UDP::Providers::Filtering.new(VSock::UDP::Providers::System.new, &.block_port(ports[1])))
    begin
      run(engine, component, settings)
    ensure
      begin
        forbidden.receive(Bytes.new(16))
        raise "a datagram got to the forbidden address"
      rescue IO::TimeoutError
      end
    end
  end

  # wasmtime has a budget that calls use up; awsm limits what the arguments of
  # one call take in host memory.
  FUEL = {
    "poll"                          => "take more than",
    "read"                          => nil,
    "write"                         => "take more than",
    "mkdir"                         => "take more than",
    "write-stream"                  => "take more than",
    "write-stream-blocking"         => "take more than",
    "resolve"                       => "take more than",
    "udp-send-many"                 => "take more than",
    "udp-send-big"                  => "take more than",
    "write-zeroes"                  => "exceeds what `check-write` permitted",
    "write-stream-buffer-too-large" => "cannot write more than 4096 bytes",
    "write-zeroes-buffer-too-large" => "cannot write more than 4096 bytes",
    "read-file-big"                 => nil,
    "read-tcp-big"                  => nil,
  }

  program "p2_cli_hostcall_fuel" do |engine, component, directory|
    File.write(File.join(directory, "1mb"), Bytes.new(1 << 20))
    FUEL.each do |argument, trap|
      settings = new_config
      settings.args = ["program", argument]
      settings.tcp = VSock::TCP.system
      settings.udp = VSock::UDP.system
      settings.preopen(".", host: directory)
      instantiate(engine, component, settings) do |instance, host|
        instance.store.max_call_size = 5000
        message = begin
          expect(argument, instance.call("wasi:cli/run@0.2.0#run"), V.ok)
          nil
        rescue ex : Awsm::Error::Trap
          ex.message.to_s
        end
        next if trap ? message.try(&.includes?(trap)) : message.nil?
        raise "#{argument}: #{message.inspect} instead of #{trap.inspect}"
      end
    end
  end

  # Interfaces that a host defines itself

  # The same interface under two names, each with an implementation of its own.
  program "p2_environment_named_imports" do |engine, component|
    {"a", "b"}.each do |name|
      engine.component_linker.interface(name) do |interface|
        interface.func("get-environment") { V.list([V.tuple(name, "0")]) }
      end
    end
    settings = new_config
    settings.env["DEFAULT"] = "0"
    run(engine, component, settings)
  end
  PROGRAMS["p3_environment_named_imports"] = PROGRAMS["p2_environment_named_imports"]

  # `a` forbids a header called "a", and `b` one called "b".
  program "p2_http_named_imports" do |engine, component|
    {"a", "b"}.each do |forbidden|
      fields = Component::HostResource(HTTP::Fields).new("fields")
      engine.component_linker.interface(forbidden) do |interface|
        interface.resource("fields", fields)
        interface.func("[constructor]fields") { fields.own(HTTP::Fields.new) }
        interface.func("[method]fields.append") do |_, args|
          next V.error(V.variant("forbidden")) if args[1] == forbidden
          fields.get(args[0]).append(args[1].as(String), args[2].as(Bytes))
          V.ok
        end
      end
    end
    run(engine, component)
  end
  PROGRAMS["p3_http_named_imports"] = PROGRAMS["p2_http_named_imports"]

  # Proposals that awsm does not come with.
  program "p2_cli_serve_config" do |engine, component|
    engine.component_linker.interface("wasi:config/store@0.2.0-rc.1") do |interface|
      interface.func("get") { |_, args| V.ok(V.option(args[0] == "hello" ? "world" : nil)) }
    end
    response = engine.http_handler(component, new_config).call(HTTP::Request.new)
    expect("content", String.new(response.body.read_all), "world")
  end

  program "p2_cli_serve_keyvalue" do |engine, component|
    bucket = Component::HostResource(Hash(String, String)).new("bucket")
    engine.component_linker.interface("wasi:keyvalue/store@0.2.0-draft") do |interface|
      interface.resource("bucket", bucket)
      interface.func("open") { |_, args| args[0] == "" ? V.ok(bucket.own({"hello" => "world"})) : V.error(V.variant("no-such-store")) }
      interface.func("[method]bucket.get") { |_, args| V.ok(V.option(bucket.get(args[0])[args[1].as(String)]?.try(&.to_slice))) }
    end
    response = engine.http_handler(component, new_config).call(HTTP::Request.new)
    expect("content", String.new(response.body.read_all), "world")
  end

  # HTTP requests that a host answers

  program "p3_http_api_bench" do |engine, component|
    {"request.new", "response.consume-body", "client.send"}.each do |api|
      settings = new_config
      settings.args = ["program", api, "1"]
      backend = Backend.new do |request|
        spawn do
          request.body.read_all
        rescue HTTP::Error
        end
        HTTP::Response.new
      end
      run(engine, component, settings, backend)
    end
  end

  # Whatever a host knows about a message survives a guest that passes it on.
  program "p3_http_extensions" do |engine, component|
    sent = nil
    answer = HTTP::Response.new
    request = HTTP::Request.new
    response = engine.http_handler(component, new_config, Backend.new { |forwarded| sent = forwarded; answer }).call(request)
    expect("the request is the same object", request.same?(sent), true)
    expect("the response is the same object", response.same?(answer), true)
  end

  # Headers about one connection do not get to the next one.
  program "p3_http_forbidden_headers" do |engine, component|
    sent = Channel(HTTP::Fields).new(1)
    handler = engine.http_handler(component, new_config, Backend.new { |request| sent.send(request.headers); HTTP::Response.new })
    socket = serve { |request| handler.call(request) }.socket.new(ADDRESS, 80)
    socket << "GET / HTTP/1.1\r\nHost: victim.internal\r\nConnection: close\r\nfoo: bar\r\n\r\n"
    socket.flush
    expect("response", socket.gets, "HTTP/1.1 200 OK")
    headers = sent.receive
    expect("host", headers.get("host"), [] of Bytes)
    expect("connection", headers.get("connection"), [] of Bytes)
    expect("foo", headers.get("foo"), ["bar".to_slice])
  end

  # A host never gets more than the `content-length` says, nor an end that comes too
  # early. The first request of the program has no body at all, so it is refused
  # before the host sees it.
  program "p3_http_outbound_request_content_length_buffered" do |engine, component|
    received = [] of {String, UInt64?}
    backend = Backend.new do |request|
      content = IO::Memory.new
      buffer = Bytes.new(100)
      begin
        while (count = request.body.read(buffer)) > 0
          content.write(buffer[0, count])
        end
        received << {content.to_s, nil}
      rescue ex : HTTP::Error
        received << {content.to_s, ex.size}
        raise ex
      end
      HTTP::Response.new
    end
    run(engine, component, new_config, backend)
    expect("bodies", received, [{"", 0_u64}, {"hello", 5_u64}, {"", 12_u64}, {"helloworld", nil}])
  end

  # Sends the request for https://example.com to a server of its own.
  class Redirect < HTTP::Client
    def send(request : HTTP::Request) : HTTP::Response
      Embedder.expect("authority", request.authority, "example.com")
      request.scheme = "http"
      request.authority = ADDRESS
      super
    end
  end

  program "p2_http_outbound_request_missing_path_and_query" do |engine, component|
    target = nil
    network = serve { |request| target = request.path_with_query; HTTP::Response.new }
    begin
      run(engine, component, new_config, Redirect.new(HTTP::Policy.new(["*"]), network))
    ensure
      expect("target", target, "/")
    end
  end
  PROGRAMS["p3_http_outbound_request_missing_path_and_query"] = PROGRAMS["p2_http_outbound_request_missing_path_and_query"]

  # Components that are composed first

  VERSE = "And the mome raths outgrabe"

  # Connects a component that imports a handler to one that exports it.
  def plug(socket : Bytes, plug : Bytes) : Bytes
    Awsm::Compose.plug(socket, [plug])
  end

  # The name of the import says nothing about where it comes from.
  def chain(socket : Bytes, plug : Bytes) : Bytes
    graph = Awsm::Compose::Graph.new
    graph.add_component("socket", socket)
    graph.add_component("plug", plug)
    graph.instantiate("plug", "plug")
    graph.instantiate("socket", "socket", {"local:local/chain-http" => Awsm::Compose::ExportRef.new("plug", "wasi:http/handler@0.3.0")})
    graph.export_all("socket")
    graph.compose_bytes
  end

  def post(content : Bytes, headers : Hash(String, String)) : HTTP::Request
    fields = HTTP::Fields.new
    headers.each { |name, value| fields.append(name, value.to_slice) }
    body = HTTP::Body.new
    trailers = HTTP::Fields.new
    trailers.append("fizz", "buzz".to_slice)
    spawn do
      body.write(content)
      body.finish(trailers)
    end
    HTTP::Request.new(fields, body)
  end

  # A handler that echoes gets and returns compressed content through these.
  # `x-host-to-host` makes it pass on the streams it got. wasmtime cannot do that
  # behind the first program, and its test demands the error.
  def check_compression(engine : Awsm::Engine, composed : Bytes) : Nil
    handler = engine.http_handler(engine.load_component(composed), new_config)
    compressed = IO::Memory.new
    Compress::Deflate::Writer.open(compressed, &.print(VERSE))
    headers = {"foo" => "bar", "content-encoding" => "deflate", "accept-encoding" => "nonexistent-encoding, deflate"}
    [headers, headers.merge({"x-host-to-host" => "true"})].each do |fields|
      response = handler.call(post(compressed.to_slice, fields))
      expect("status", response.status, 200)
      expect("foo", response.headers.get("foo"), ["bar".to_slice])
      expect("content-encoding", response.headers.get("content-encoding"), ["deflate".to_slice])
      expect("content-length", response.headers.get("content-length"), [] of Bytes)
      content = IO::Memory.new(response.body.read_all)
      expect("content", Compress::Deflate::Reader.open(content, &.gets_to_end), VERSE)
      expect("trailer", response.body.trailers.try(&.get("fizz")), ["buzz".to_slice])
      response.close
    end
  end

  program "p3_http_middleware" do |engine, _, _, components|
    middleware, echo = components
    composed = plug(middleware, echo)
    check_compression(engine, composed)

    # An error that the last component reports about the request, without ever
    # answering it, gets back to the host through both others.
    handler = engine.http_handler(engine.load_component(plug(middleware, composed)), new_config)
    handler.time_limit = 10.seconds
    request = post(VERSE.to_slice, {"inject-transmission-error" => "true"})
    spawn do
      handler.call(request)
    rescue Awsm::Error::Base
    end
    expect("error", request.transmission.wait.try(&.message.try(&.includes?("Injected error by echo service"))), true)
  end

  program "p3_http_middleware_with_chain" do |engine, _, _, components|
    middleware, echo = components
    check_compression(engine, chain(middleware, echo))
  end
end

name, directory = ARGV.shift(2)
components = ARGV.map { |path| File.read(path).to_slice }
engine = Awsm::Engine.new
begin
  Embedder::PROGRAMS[name].call(engine, engine.load_component(components[0]), directory, components)
rescue ex
  abort "#{name}: #{ex.inspect_with_backtrace}"
end
