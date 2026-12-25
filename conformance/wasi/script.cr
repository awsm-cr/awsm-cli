require "file_utils"
require "json"
require "../support/service"
require "../support/upstream"

# What a test of the WASI testsuite does with its program, step by step. A JSON file
# beside the program describes it. Without one, the program must exit with 0.
class Script
  @description : JSON::Any
  @guest : Guest?
  @servers = [] of Upstream
  @sockets = {} of String => TCPSocket
  @address : Socket::IPAddress?

  # *directory* is for the test's copy of its files.
  def initialize(@cli : String, @program : String, @directory : String, @timeout : Time::Span)
    path = @program.rchop(".wasm") + ".json"
    @description = File.exists?(path) ? JSON.parse(File.read(path)) : JSON.parse("{}")
  end

  # Returns what went wrong, if anything did.
  def run : String?
    operations.each { |operation| perform(operation) }
    nil
  rescue failure : Failed | IO::Error
    # The guest may not have told everything yet.
    @guest.try(&.kill)
    errors = @guest.try { |guest| String.new(guest.errors.bytes[-600..]? || guest.errors.bytes).scrub } || ""
    message = failure.message || failure.class.name
    errors.empty? || message.includes?(errors) ? message : "#{message}\n#{errors}"
  ensure
    @guest.try(&.kill)
    @sockets.each_value(&.close)
    @servers.each(&.close)
  end

  # Older tests only say what the program gets, and what it must print and exit with.
  private def operations : Array(JSON::Any)
    @description["operations"]?.try(&.as_a) || begin
      steps = [@description.as_h.select("args", "env", "root").merge({"type" => JSON::Any.new("run")})]
      {"stdout", "stderr"}.each do |name|
        next unless payload = @description[name]?
        steps << {"type" => JSON::Any.new("read"), "id" => JSON::Any.new(name), "payload" => payload}
      end
      steps << @description.as_h.select("exit_code").merge({"type" => JSON::Any.new("wait")})
      steps.map { |step| JSON::Any.new(step) }
    end
  end

  private def perform(operation : JSON::Any) : Nil
    case type = operation["type"].as_s
    when "run"     then start(operation)
    when "write"   then guest.write(operation["payload"].as_s.to_slice)
    when "read"    then read(operation)
    when "wait"    then wait(operation["exit_code"]?.try(&.as_i) || 0)
    when "connect" then connect(operation["id"]?.try(&.as_s) || "server")
    when "send"    then socket(operation).write(operation["payload"].as_s.to_slice)
    when "recv"    then receive(operation)
    when "request" then request(operation)
    when "kill"    then guest.signal(Signal.parse((operation["signal"]?.try(&.as_s) || "SIGTERM").lchop("SIG")))
    else                raise Failed.new("unknown operation #{type}")
    end
  end

  private def guest : Guest
    @guest || raise Failed.new("the program does not run yet")
  end

  private def start(operation : JSON::Any) : Nil
    command = [@cli] + (@description["world"]? == "wasi:http/service" ? ["serve", "--addr", "127.0.0.1:0"] : ["run"])
    proposals = @description["proposals"]?.try(&.as_a.map(&.as_s)) || [] of String
    command.push("--allow-http", "--allow-private-network") if proposals.includes?("http")
    command << "--allow-network" if proposals.includes?("sockets")
    environment = operation["env"]?.try(&.as_h?.try(&.transform_values(&.as_s))) || {} of String => String
    environment.merge(start_servers).each { |name, value| command.push("--env", "#{name}=#{value}") }
    if root = operation["root"]?.try(&.as_s?)
      Dir.mkdir_p(@directory)
      copy = File.join(@directory, "root")
      FileUtils.cp_r(File.join(File.dirname(@program), root), copy)
      command.push("--dir", "#{copy}::/")
    end
    command << @program
    command.concat(operation["args"]?.try(&.as_a.map(&.as_s)) || [] of String)
    @guest = Guest.new(command, @timeout)
  end

  # Starts the servers that the test describes. Returns the variables that tell the
  # program where they are.
  private def start_servers : Hash(String, String)
    servers = @description["servers"]?.try(&.as_a) || [] of JSON::Any
    servers.to_h do |description|
      server = Upstream.new { |exchange| answer(exchange, description["endpoints"].as_a) }
      @servers << server
      address = server.address
      server.close if description["kind"]? == "closed"
      {"HTTP_SERVER_#{description["name"].as_s.upcase.gsub('-', '_')}", address}
    end
  end

  private def answer(exchange : Upstream::Exchange, endpoints : Array(JSON::Any)) : Nil
    body = exchange.body
    endpoint = endpoints.find { |endpoint| endpoint["method"] == exchange.method && endpoint["path"] == exchange.target }
    close = [{"Connection", "close"}]
    return exchange.respond(404, close, Bytes.empty) unless endpoint
    case mode = endpoint["mode"]?.try(&.as_s) || "fixed"
    when "echo-body" then return exchange.respond(200, close, body.content)
    when "echo-headers"
      fields = close + [{"x-request-method", exchange.method}, {"x-request-path", exchange.target}]
      fields.concat(exchange.head.fields.map { |name, value| {"x-echo-#{name.downcase}", value} })
      fields.concat(body.trailers.map { |name, value| {"x-trailer-#{name.downcase}", value} })
      return exchange.respond(200, fields, Bytes.empty)
    when "fixed"
    else raise "unknown mode #{mode}"
    end
    response = endpoint["response"]
    status, fields = response["status"].as_i, close + fields(response["headers"]?)
    if chunks = response["chunks"]?
      exchange.respond(status, fields, chunks.as_a.map(&.as_s), fields(response["trailers"]?))
    else
      exchange.respond(status, fields, (response["body"]?.try(&.as_s) || "").to_slice)
    end
  end

  private def fields(object : JSON::Any?) : HTTP1::Fields
    object ? object.as_h.map { |name, value| {name, value.as_s} } : HTTP1::Fields.new
  end

  private def read(operation : JSON::Any) : Nil
    name, wanted = operation["id"]?.try(&.as_s) || "stdout", operation["payload"]?.try(&.as_s) || ""
    stream = case name
             when "stdout" then guest.output
             when "stderr" then guest.errors
             else               raise Failed.new("unknown stream #{name}")
             end
    found = String.new(stream.take(wanted.bytesize))
    expect(found == wanted, "#{name} is #{found.inspect}, expected #{wanted.inspect}")
  end

  private def wait(wanted : Int32) : Nil
    code = guest.wait
    # A test may expect a failing guest; that must not be confused with awsm failing.
    failed = code != 0 && String.new(guest.errors.bytes).scrub.matches?(/^Error: /m)
    expect(!failed, "exit code #{code}: awsm failed")
    expect(code == wanted, "exit code #{code || "none"}: #{guest}")
  end

  # Connects to the address that the program prints.
  private def connect(id : String) : Nil
    line = guest.output.line || raise Failed.new("guest printed no address")
    host, _, port = line.strip.rpartition(':')
    number = port.to_i? || raise Failed.new("guest printed no address but #{line.inspect}")
    @sockets[id] = socket = TCPSocket.new(host.lchop('[').rchop(']'), number, connect_timeout: @timeout)
    socket.read_timeout = socket.write_timeout = @timeout
    socket.sync = true
  end

  private def socket(operation : JSON::Any) : TCPSocket
    id = operation["id"]?.try(&.as_s) || "server"
    @sockets[id]? || raise Failed.new("nothing is connected as #{id}")
  end

  private def receive(operation : JSON::Any) : Nil
    wanted = operation["payload"].as_s
    found = Bytes.new(wanted.bytesize)
    size = 0
    while size < found.size && (count = socket(operation).read(found[size..])) > 0
      size += count
    end
    text = String.new(found[0, size])
    expect(text == wanted, "received #{text.inspect}")
  end

  private def request(operation : JSON::Any) : Nil
    address = @address ||= Service.address(guest)
    method, target = operation["method"]?.try(&.as_s) || "GET", operation["path"]?.try(&.as_s) || "/"
    content = operation["body"]?.try(&.as_s).presence.try(&.to_slice)
    content ||= Bytes.empty if method.in?("POST", "PUT", "PATCH")
    wanted = operation["response"]?.try(&.as_h) || {} of String => JSON::Any
    response = HTTP1.request(address, @timeout, method, target, [{"Host", address.to_s}] + fields(operation["headers"]?), content)
    expect(!response.cut_short?, "#{target}: the response is incomplete")
    expect(response.status == (wanted["status"]?.try(&.as_i) || 200), "#{target}: status #{response.status}, body #{response.text[0, 200].inspect}")
    fields(wanted["headers"]?).each do |name, value|
      expect(response[name]? == value, "#{target}: header #{name} is #{response[name]?.inspect}")
    end
    if body = wanted["body"]?
      expect(response.text == body.as_s, "#{target}: body #{response.text.inspect}")
    end
  end
end
