require "option_parser"
require "./logging"

class Awsm::CLI
  # :nodoc:
  # One `awsm` subcommand.
  abstract class Command
    # Files larger than this are refused rather than read into memory.
    MAX_FILE_SIZE = 1_i64 << 30

    @file : String?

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
      @logging.start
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

    protected abstract def usage : String

    # Does the work, given the arguments left after options and file.
    protected abstract def execute(arguments : Array(String)) : Int32

    protected def takes_arguments? : Bool
      false
    end

    protected def file : String
      @file || raise UsageError.new("no input file given")
    end

    protected def read_input : Bytes
      File.open(file) do |io|
        raise Error::Base.new("#{file} is not a regular file") unless io.info.file?
        raise Error::Base.new("#{file} is too large") if io.size > MAX_FILE_SIZE
        io.getb_to_end
      end
    end
  end

  # :nodoc:
  # What a WebAssembly binary holds, by its preamble.
  enum Kind
    Module
    Component

    def self.of(bytes : Bytes) : Kind
      unless bytes.size >= 8 && bytes[0, 4] == Bytes[0x00, 0x61, 0x73, 0x6d]
        raise Error::Base.new("not a WebAssembly binary")
      end
      layer = IO::ByteFormat::LittleEndian.decode(UInt16, bytes[6, 2])
      case layer
      when 0 then Module
      when 1 then Component
      else        raise Error::Base.new("unknown WebAssembly layer #{layer}")
      end
    end
  end
end
