require "./backtrace"
require "./guest_command"

class Awsm::CLI
  # :nodoc:
  # `awsm run`
  class Run < GuestCommand
    @invoke : String?
    @backtrace = Backtrace.new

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
      super
      parser.on("--tcp-listen HOST:PORT", "Hand the program a listening socket") { |text| add_listener(text) }
      parser.on("--threads N", "Let a core module start N threads besides its first") do |text|
        number = text.to_i32?
        raise UsageError.new("--threads needs a positive number") unless number && number > 0
        @config.max_threads = number
      end
      parser.on("--invoke NAME", "Call this export with ARGUMENTS and print its results") { |name| @invoke = name }
    end

    def explain(trap : Error::Trap) : String?
      @backtrace.describe(trap)
    end

    protected def time_limit_help : String
      "Stop the program after this time"
    end

    protected def execute(arguments : Array(String)) : Int32
      limit = @time_limit || return start(arguments)
      result = Channel(Int32 | Exception).new(1)
      spawn(name: "awsm-run") do
        result.send(start(arguments))
      rescue ex
        result.send(ex)
      end
      select
      when outcome = result.receive
        outcome.is_a?(Exception) ? raise(outcome) : outcome
      when timeout(limit)
        # The program ends with the process.
        raise Error::Trap.new("timed out")
      end
    end

    private def start(arguments : Array(String)) : Int32
      source = read_source
      engine = build_engine
      @config.args = [Path[file].basename]
      @config.args.concat(arguments) unless @invoke
      @config.stdin = @input
      connect_output
      return run_component(engine, encode(source)) if source.component?
      mod = source.binary? ? engine.load_bytes(source.bytes) : engine.load_wat(source.text)
      @backtrace.add(mod.module, source.binary? ? source.bytes : nil)
      if @config.max_threads > 0
        processors = Math.min(@config.max_threads.to_i64 + 1, System.cpu_count.to_i64).to_i32
        @config.thread_context = Fiber::ExecutionContext::Parallel.new("awsm-guest", processors)
      end
      instance = engine.instantiate_wasi(mod, @config)
      if name = @invoke
        invoke(instance, name, arguments)
      else
        instance.run
      end
    rescue exit : WASI::Exit
      exit.code.to_i32!
    end

    # Turning text into a component is no part of loading it, but takes about as
    # long, and `--timeout` has to work meanwhile.
    private def encode(source : Source) : Bytes
      WorkLimit.new.apply { source.binary }
    end

    private def run_component(engine : Engine, bytes : Bytes) : Int32
      raise UsageError.new("--invoke only works with core modules") if @invoke
      raise UsageError.new("--threads only works with core modules") if @config.max_threads > 0
      raise UsageError.new("--tcp-listen only works with core modules") unless @config.listeners.empty?
      component = engine.load_component(bytes)
      @backtrace.add(component.definition)
      engine.run_component(component, @config, http_client)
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
      case value.kind
      when .i32? then value.as_i32.to_s
      when .i64? then value.as_i64.to_s
      when .f32? then value.as_f32.to_s
      when .f64? then value.as_f64.to_s
      else            value.to_s
      end
    end

    private def add_listener(text : String) : Nil
      host, _, port = text.rpartition(':')
      number = port.to_u16? || raise UsageError.new("--tcp-listen needs HOST:PORT")
      @config.listen(VSock::TCP.system.server.new(host.lchop('[').rchop(']'), number.to_i32))
    end
  end
end
