class Awsm::CLI
  # `awsm run`
  # :nodoc:
  class Run < Command
    @config = WASI::Config.new
    @invoke : String?
    # Metered even when unlimited: unmetered calls between functions fail in
    # awsm-runtime's JIT bridge.
    @fuel : UInt64 = UInt64::MAX

    def self.summary : String
      "Run a WebAssembly program"
    end

    protected def usage : String
      "run [OPTIONS] FILE [ARGUMENTS...]"
    end

    protected def takes_arguments? : Bool
      true
    end

    protected def define(parser : OptionParser) : Nil
      parser.on("--env NAME[=VALUE]", "Set an environment variable, or pass on the host's") { |text| add_variable(text) }
      parser.on("--dir HOST[::GUEST]", "Give the program access to a directory") { |text| add_directory(text, read_only: false) }
      parser.on("--read-only-dir HOST[::GUEST]", "Give the program read access to a directory") { |text| add_directory(text, read_only: true) }
      parser.on("--tcp-listen HOST:PORT", "Hand the program a listening socket") { |text| add_listener(text) }
      parser.on("--allow-network", "Let a component open sockets and look up names") do
        @config.tcp = VSock::TCP.system
        @config.udp = VSock::UDP.system
      end
      parser.on("--invoke NAME", "Call this export with ARGUMENTS and print its results") { |name| @invoke = name }
      parser.on("--fuel N", "Trap after N instructions") do |text|
        @fuel = text.to_u64? || raise UsageError.new("--fuel needs a number")
      end
    end

    protected def execute(arguments : Array(String)) : Int32
      bytes = read_input
      engine = Engine.new(Runtime::ExecutionLimits.new(
        max_instructions: @fuel, max_memories: 100_u32, max_tables: 100_u32), cache_size: 0)
      @config.args = [Path[file].basename]
      @config.args.concat(arguments) unless @invoke
      @config.stdin = @input
      @config.stdout = @output
      @config.stderr = @error
      return run_component(engine, bytes) if component?(bytes)
      mod = binary?(bytes) ? engine.load_bytes(bytes) : engine.load_wat(String.new(bytes))
      instance = engine.instantiate_wasi(mod, @config)
      if name = @invoke
        invoke(instance, name, arguments)
      else
        instance.run
      end
    rescue exit : WASI::Exit
      exit.code.to_i32!
    end

    private def binary?(bytes : Bytes) : Bool
      bytes[0]? == 0
    end

    private def component?(bytes : Bytes) : Bool
      binary?(bytes) && Kind.of(bytes).component?
    end

    private def run_component(engine : Engine, bytes : Bytes) : Int32
      raise UsageError.new("--invoke only works with core modules") if @invoke
      raise UsageError.new("--tcp-listen only works with core modules") unless @config.listeners.empty?
      engine.run_component(engine.load_component(bytes), @config)
    end

    private def invoke(instance : Engine::Instance, name : String, arguments : Array(String)) : Int32
      instance.call("_initialize") if instance.exports_function?("_initialize")
      params = instance.function_type(name).params.types
      raise Error::WrongNumberOfArguments.new(params.size, arguments.size) unless params.size == arguments.size
      values = params.map_with_index { |type, index| parse_value(type, arguments[index]) }
      instance.call(name, values).each { |value| @output.puts format(value) }
      0
    ensure
      instance.close
    end

    private def parse_value(type : Types::ValueType, text : String) : Value
      value = case type
              when .i32? then (text.to_i32? || text.to_u32?.try(&.to_i32!)).try { |number| Value.i32(number) }
              when .i64? then (text.to_i64? || text.to_u64?.try(&.to_i64!)).try { |number| Value.i64(number) }
              when .f32? then text.to_f32?.try { |number| Value.f32(number) }
              when .f64? then text.to_f64?.try { |number| Value.f64(number) }
              else            raise Error::Base.new("cannot pass a #{type} on the command line")
              end
      value || raise Error::Base.new("#{text.inspect} is not an #{type}")
    end

    private def format(value : Value) : String
      case value
      when .i32? then value.as_i32.to_s
      when .i64? then value.as_i64.to_s
      when .f32? then value.as_f32.to_s
      when .f64? then value.as_f64.to_s
      else            value.to_s
      end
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

    private def add_listener(text : String) : Nil
      host, _, port = text.rpartition(':')
      number = port.to_u16? || raise UsageError.new("--tcp-listen needs HOST:PORT")
      @config.listen(VSock::TCP.system.server.new(host.lchop('[').rchop(']'), number.to_i32))
    end
  end
end
