require "option_parser"
require "./logging"
require "./source"

class Awsm::CLI
  # :nodoc:
  # One `awsm` subcommand.
  abstract class Command
    # Files larger than this are refused rather than read into memory.
    MAX_FILE_SIZE = 1_i64 << 30

    @file : String?
    @shared_everything = false

    def initialize(@output : IO, @error : IO, @input : IO, @logging : Logging)
    end

    # Parses *args* and runs the command.
    def call(args : Array(String)) : Int32
      rest = args.dup
      help = false
      OptionParser.parse(rest) do |parser|
        parser.banner = "Usage: awsm #{usage}\n\n#{self.class.summary}\n"
        parser.on("-i FILE", "--input=FILE", "The input file, instead of naming it last") { |path| @file = path }
        define(parser)
        @logging.define(parser)
        parser.on("-h", "--help", "Show this help") do
          @output.puts parser
          help = true
          parser.stop
        end
        # Everything after the first plain argument belongs to the guest.
        parser.before_each { |arg| parser.stop if takes_arguments? && !arg.starts_with?('-') }
        parser.invalid_option { |flag| raise UsageError.new("unknown option: #{flag}") }
        parser.missing_option { |flag| raise UsageError.new("#{flag} needs a value") }
      end
      return 0 if help
      @logging.start(logs_warnings?)
      @file ||= rest.shift?
      raise UsageError.new("unexpected argument: #{rest.first}") unless rest.empty? || takes_arguments?
      execute(rest)
    end

    # What is known about where a trap of this command's program happened.
    def explain(trap : Error::Trap) : String?
    end

    # Defines the options only this command has.
    protected def define(parser : OptionParser) : Nil
    end

    # Defines the option that allows an unfinished proposal.
    protected def define_proposals(parser : OptionParser) : Nil
      parser.on("--shared-everything", "Allow the unfinished proposal shared-everything-threads") { @shared_everything = true }
    end

    # Raises unless *source* is valid, and returns it decoded.
    protected def validate(source : Source) : AST::Module | Component::AST::Component
      if source.component?
        source.component.tap { |component| Component::Validator.validate(component, shared_everything: @shared_everything) }
      else
        source.core_module.tap { |mod| Validation::Validator.validate(mod, shared_everything: @shared_everything) }
      end
    end

    protected abstract def usage : String

    # Does the work, given the arguments left after options and file.
    protected abstract def execute(arguments : Array(String)) : Int32

    protected def takes_arguments? : Bool
      false
    end

    # Whether warnings are printed without any logging option.
    protected def logs_warnings? : Bool
      false
    end

    protected def file : String
      @file || raise UsageError.new("no input file given")
    end

    protected def read_input(path : String = file) : Bytes
      File.open(path) do |io|
        raise Error::Base.new("#{path} is not a regular file") unless io.info.file?
        raise Error::Base.new("#{path} is too large") if io.size > MAX_FILE_SIZE
        io.getb_to_end
      end
    end

    # The input file, or another one, as WebAssembly.
    protected def read_source(path : String = file) : Source
      Source.new(path, read_input(path))
    end
  end
end
