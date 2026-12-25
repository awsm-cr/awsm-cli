require "./command"

class Awsm::CLI
  # :nodoc:
  # A subcommand that runs guest code, with the options that grant it access.
  abstract class GuestCommand < Command
    @config = WASI::Config.new
    @fuel : UInt64?
    @http_hosts = [] of String
    @private_network = false
    @time_limit : Time::Span?

    protected def define(parser : OptionParser) : Nil
      parser.on("--env NAME[=VALUE]", "Set an environment variable, or pass on the host's") { |text| add_variable(text) }
      parser.on("--dir HOST[::GUEST]", "Give the program access to a directory") { |text| add_directory(text, read_only: false) }
      parser.on("--read-only-dir HOST[::GUEST]", "Give the program read access to a directory") { |text| add_directory(text, read_only: true) }
      parser.on("--allow-network", "Let a component open sockets and look up names") do
        @config.tcp = VSock::TCP.system
        @config.udp = VSock::UDP.system
      end
      parser.on("--allow-http", "Let a component send HTTP requests to any public host") { @http_hosts << "*" }
      parser.on("--allow-http-host HOST", "Let a component send HTTP requests to this host") { |host| @http_hosts << host }
      parser.on("--allow-private-network", "Let HTTP requests reach private and local addresses") { @private_network = true }
      parser.on("--cwd PATH", "Tell a component to start in this directory of its own") { |path| @config.cwd = path }
      parser.on("--fuel N", "Trap after N instructions") do |text|
        @fuel = text.to_u64? || raise UsageError.new("--fuel needs a number")
      end
      parser.on("--timeout SECONDS", time_limit_help) do |text|
        seconds = text.to_f64?
        raise UsageError.new("--timeout needs a number of seconds") unless seconds && 0 < seconds < 1e9
        @time_limit = seconds.seconds
      end
      parser.on("--max-resources N", "Let the program hold N files, sockets and the like at once") do |text|
        number = text.to_i32?
        raise UsageError.new("--max-resources needs a positive number") unless number && number > 0
        @config.max_descriptors = number
      end
    end

    protected abstract def time_limit_help : String

    protected def build_engine : Engine
      Engine.new(Runtime::ExecutionLimits.new(max_instructions: @fuel), cache_size: 0)
    end

    # Gives the guest the output streams. A closed one is an error that it learns
    # about, rather than the end of the process.
    protected def connect_output : Nil
      {@output, @error}.each do |stream|
        stream.exit_on_broken_pipe = false if stream.is_a?(::IO::FileDescriptor)
      end
      @config.stdout = @output
      @config.stderr = @error
    end

    # Sends the guest's HTTP requests, if it may send any.
    protected def http_client : WASI::HTTP::Client?
      return nil if @http_hosts.empty?
      policy = WASI::HTTP::Policy.new(@http_hosts)
      policy.allowed_ports = nil
      policy.allow_private_networks = @private_network
      WASI::HTTP::Client.new(policy, VSock::TCP.system)
    end

    protected def binary?(bytes : Bytes) : Bool
      bytes[0]? == 0
    end

    protected def component?(bytes : Bytes) : Bool
      binary?(bytes) && Kind.of(bytes).component?
    end

    private def add_variable(text : String) : Nil
      name, separator, value = text.partition('=')
      raise UsageError.new("--env needs NAME or NAME=VALUE") if name.empty?
      if separator.empty?
        ENV[name]?.try { |inherited| @config.env[name] = inherited }
      else
        @config.env[name] = value
      end
    end

    private def add_directory(text : String, read_only : Bool) : Nil
      host, separator, guest = text.partition("::")
      @config.preopen(separator.empty? ? host : guest, host: host, read_only: read_only)
    end
  end
end
