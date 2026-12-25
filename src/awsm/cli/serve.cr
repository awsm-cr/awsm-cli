require "./guest_command"

class Awsm::CLI
  # :nodoc:
  # `awsm serve`
  class Serve < GuestCommand
    @address = ::Socket::IPAddress.new("127.0.0.1", 8080)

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
    end

    protected def max_memory_help : String
      "#{super}, instead of 256"
    end

    protected def time_limit_help : String
      "Stop a component that takes longer to answer a request"
    end

    # Serves until interrupted.
    protected def execute(arguments : Array(String)) : Int32
      source = read_source
      raise Error::Base.new("only components can serve HTTP") unless source.component?
      # Clients learn only that something went wrong; the operator sees what.
      ::Log.setup("awsm.*", :warn, ::Log::IOBackend.new(@error, dispatcher: :sync))
      engine = build_engine
      connect_output
      handler = engine.http_handler(engine.load_component(source.binary), @config, http_client)
      handler.time_limit = @time_limit
      listener = VSock::TCP.system.server.new(@address.address, @address.port)
      server = WASI::HTTP::Server.new(listener) { |request| handler.call(request) }
      Process.on_terminate { server.close }
      @error.puts "Serving on http://#{server.local_address}/"
      @error.flush
      server.listen
      0
    ensure
      Process.restore_interrupts!
    end

    private def parse_address(text : String) : ::Socket::IPAddress
      ::Socket::IPAddress.parse("tcp://#{text}")
    rescue ::Socket::Error | URI::Error
      raise UsageError.new("--addr needs IP:PORT")
    end
  end
end
