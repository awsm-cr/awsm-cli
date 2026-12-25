require "log"
require "logit"
require "logit/integrations/crystal_log_adapter"
require "option_parser"

class Awsm::CLI
  # :nodoc:
  Log = ::Log.for(self)

  # :nodoc:
  # The logging options every command accepts.
  class Logging
    LEVELS = [::Log::Severity::Error, ::Log::Severity::Warn, ::Log::Severity::Info, ::Log::Severity::Debug, ::Log::Severity::Trace]

    @verbosity = 0
    @file : String?
    @otlp : String? = ENV["OTLP_ENDPOINT"]?
    @configured = false

    def initialize(@error : IO)
    end

    def define(parser : OptionParser) : Nil
      parser.on("-v", "--verbose", "Log more to stderr; repeat for info, debug and trace") { @verbosity += 1 }
      parser.on("-l FILE", "--log-file=FILE", "Write all logs to FILE as JSON") { |path| @file = path }
      parser.on("--otlp=URL", "Send logs and traces to an OTLP endpoint") { |url| @otlp = url }
    end

    # Takes logging options in front of the command name.
    def parse_leading(args : Array(String)) : Array(String)
      rest = args.dup
      OptionParser.parse(rest) do |parser|
        define(parser)
        parser.on("-h", "--help", "") { rest = ["help"]; parser.stop }
        parser.on("--version", "") { rest = ["version"]; parser.stop }
        parser.before_each { |arg| parser.stop unless arg.starts_with?('-') }
        parser.invalid_option { |flag| raise UsageError.new("unknown option: #{flag}") }
        parser.missing_option { |flag| raise UsageError.new("#{flag} needs a value") }
      end
      rest
    end

    # Starts logging as the options asked. Without any, only commands that run
    # unattended log: their *warnings*.
    def start(warnings : Bool) : Nil
      exports = !@file.nil? || !@otlp.nil?
      return unless exports || warnings || @verbosity > 0
      verbosity = warnings ? Math.max(@verbosity, 1) : @verbosity
      ::Log.setup do |log|
        console = ::Log::IOBackend.new(@error, dispatcher: :sync)
        log.bind("awsm.*", LEVELS[verbosity.clamp(0, LEVELS.size - 1)], console)
        log.bind("*", :trace, export) if exports
      end
    end

    # Sends everything to the file and the collector.
    private def export : ::Log::Backend
      Logit.configure do |config|
        if path = @file
          config.add_backend(Logit::Backend::File.new(
            path: path, name: "log", level: Logit::LogLevel::Trace, formatter: Logit::Formatter::JSON.new))
        end
        if url = @otlp
          config.otlp(url, resource_attributes: {"service.name" => "awsm", "service.version" => VERSION})
        end
      end
      @configured = true
      Logit::Integrations::CrystalLogAdapter.new(:sync)
    end

    def flush : Nil
      Logit::Tracer.default.flush if @configured
    end
  end
end
