require "./guest_command"

class Awsm::CLI
  # :nodoc:
  # `awsm serve`
  class Serve < GuestCommand
    @address = ::Socket::IPAddress.new("127.0.0.1", 8080)
    @filters = [] of String

    # Many instances may run at once.
    @max_memory : UInt64? = 256_u64 << 20

    def self.summary : String
      "Answer HTTP requests with a component"
    end

    protected def usage : String
      "serve [OPTIONS] FILE"
    end

    protected def define(parser : OptionParser) : Nil
      super
      parser.on("--addr IP:PORT", "Listen there instead of 127.0.0.1:8080; port 0 picks one") { |text| @address = parse_address(text) }
      parser.on("--filter FILE", "Let this wasi:http/filter component change requests and responses; the first one is the outermost") { |path| @filters << path }
    end

    protected def max_memory_help : String
      "#{super}, instead of 256"
    end

    protected def time_limit_help : String
      "Stop a component that takes longer to answer a request"
    end

    # Clients learn only that something went wrong; the operator sees what.
    protected def logs_warnings? : Bool
      true
    end

    # Serves until interrupted.
    protected def execute(arguments : Array(String)) : Int32
      component = binary_of(read_source)
      filters = @filters.map { |path| binary_of(read_source(path)) }
      engine = build_engine
      connect_output
      client = http_client
      handler = engine.http_handler(engine.load_component(component), @config, client)
      handler.time_limit = @time_limit
      answer = ->handler.call(WASI::HTTP::Request)
      filters.reverse_each { |filter| answer = filtered(engine.http_filter(engine.load_component(filter), @config, client), answer) }
      listener = VSock::TCP.system.server.new(@address.address, @address.port)
      server = WASI::HTTP::Server.new(listener, &answer)
      Process.on_terminate { server.close }
      @error.puts "Serving on http://#{server.local_address}/"
      @error.flush
      server.listen
      0
    ensure
      Process.restore_interrupts!
    end

    private def binary_of(source : Source) : Bytes
      raise Error::Base.new("only components can serve HTTP") unless source.component?
      source.binary
    end

    private def filtered(filter : WASI::HTTP::ComponentFilter, handler : WASI::HTTP::Request -> WASI::HTTP::Response) : WASI::HTTP::Request -> WASI::HTTP::Response
      filter.time_limit = @time_limit
      ->(request : WASI::HTTP::Request) { filter.call(request) { |forwarded| handler.call(forwarded) } }
    end

    private def parse_address(text : String) : ::Socket::IPAddress
      ::Socket::IPAddress.parse("tcp://#{text}")
    rescue ::Socket::Error | URI::Error
      raise UsageError.new("--addr needs IP:PORT")
    end
  end
end
