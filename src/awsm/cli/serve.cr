require "./guest_command"

class Awsm::CLI
  # :nodoc:
  # `awsm serve`
  class Serve < GuestCommand
    @address = ::Socket::IPAddress.new("127.0.0.1", 8080)
    @filters = [] of String

    # Many instances may run at once.
    @max_memory : UInt64? = 256_u64 << 20
    @max_total_memory : UInt64? = 2048_u64 << 20
    @time_limit = 30.seconds.as(Time::Span?)
    @max_connections = 256
    @minimum_rate : Int32? = 240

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
      parser.on("--max-total-memory MIB", "Let the instances of all requests together use this much memory instead of 2048, or \"none\" for no limit") do |text|
        @max_total_memory = optional(text, "--max-total-memory").try { |megabytes| megabytes.to_u64 << 20 }
      end
      parser.on("--max-connections N", "Answer this many requests at once instead of 256") do |text|
        @max_connections = optional(text, "--max-connections") || raise UsageError.new("--max-connections needs a positive number")
      end
      parser.on("--min-rate BYTES", "Drop clients that send or receive less than this per second for a minute, instead of 240, or \"none\"") do |text|
        @minimum_rate = optional(text, "--min-rate")
      end
    end

    protected def max_memory_help : String
      "#{super}, instead of 256"
    end

    protected def time_limit_help : String
      "Stop a component that takes longer than this to answer a request, instead of 30, or \"none\" to let it"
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
      handler.memory_budget = budget = @max_total_memory.try { |bytes| Runtime::MemoryBudget.new(bytes) }
      answer = ->handler.call(WASI::HTTP::Request)
      filters.reverse_each { |filter| answer = filtered(engine.http_filter(engine.load_component(filter), @config, client), budget, answer) }
      listener = VSock::TCP.system.server.new(@address.address, @address.port)
      server = WASI::HTTP::Server.new(listener, @max_connections, &answer)
      server.minimum_rate = @minimum_rate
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

    private def filtered(filter : WASI::HTTP::ComponentFilter, budget : Runtime::MemoryBudget?, handler : WASI::HTTP::Request -> WASI::HTTP::Response) : WASI::HTTP::Request -> WASI::HTTP::Response
      filter.time_limit = @time_limit
      filter.memory_budget = budget
      ->(request : WASI::HTTP::Request) { filter.call(request) { |forwarded| handler.call(forwarded) } }
    end

    # A positive number, or nil for "none".
    private def optional(text : String, option : String) : Int32?
      return nil if text == "none"
      number = text.to_i32?
      raise UsageError.new("#{option} needs a positive number") unless number && number > 0
      number
    end

    private def parse_address(text : String) : ::Socket::IPAddress
      ::Socket::IPAddress.parse("tcp://#{text}")
    rescue ::Socket::Error | URI::Error
      raise UsageError.new("--addr needs IP:PORT")
    end
  end
end
