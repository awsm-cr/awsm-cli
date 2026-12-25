require "awsm"
require "./cli/command"
require "./cli/run"
require "./cli/serve"
require "./cli/convert"
require "./cli/inspect"
require "./cli/printable"
require "./cli/wit"

module Awsm
  # The `awsm` command-line tool.
  #
  # Results go to *output* and diagnostics to *error*. A guest started by `run`
  # uses the given streams too.
  #
  # ```
  # output = IO::Memory.new
  # Awsm::CLI.new(output: output).run(["validate", "program.wasm"]) # => 0
  # ```
  class CLI
    # Exit codes besides the guest's own, matching wasmtime.
    FAILURE =   1
    USAGE   =   2
    TRAPPED = 134

    # :nodoc:
    # Raised for command lines that make no sense.
    class UsageError < Error::Base
    end

    COMMANDS = {
      "run"             => Run,
      "serve"           => Serve,
      "validate"        => Validate,
      "inspect"         => Inspect,
      "assemble"        => Assemble,
      "disassemble"     => Disassemble,
      "compile"         => Compile,
      "component-new"   => ComponentNew,
      "parse-component" => ParseComponent,
      "parse-wit"       => ParseWIT,
    } of String => Command.class

    def initialize(@output : IO = STDOUT, @error : IO = STDERR, @input : IO = STDIN)
    end

    # Runs one command line and returns the process exit code.
    #
    # `run` returns the guest's exit code, or `TRAPPED` if it trapped. Bad usage
    # is `USAGE` and any other failure `FAILURE`.
    def run(args : Array(String)) : Int32
      logging = Logging.new(@error)
      rest = logging.parse_leading(args)
      case name = rest.shift?
      when nil, "help", "-h", "--help"
        print_help
        0
      when "version", "--version"
        @output.puts "awsm #{VERSION}"
        0
      else
        type = COMMANDS[name]? || raise UsageError.new("unknown command: #{name}")
        command = type.new(@output, @error, @input, logging)
        command.call(rest)
      end
    rescue ex : UsageError
      @error.puts "Error: #{ex.message}", "Run 'awsm help' for usage."
      USAGE
    rescue ex : Error::Trap
      @error.puts "Error: wasm trap: #{Printable.text(ex.message)}"
      command.try(&.explain(ex)).try { |calls| @error.puts calls }
      TRAPPED
    rescue ex
      @error.puts "Error: #{Printable.text(ex.message)}"
      Log.debug(exception: ex) { "failed" }
      FAILURE
    ensure
      logging.try(&.flush)
      flush_output
    end

    private def flush_output : Nil
      @output.flush
    rescue ex : IO::Error
      # The guest was told already that nobody reads its output.
      raise ex unless ex.os_error == Errno::EPIPE
    end

    private def print_help : Nil
      @output.puts "Usage: awsm COMMAND [OPTIONS] FILE", "", "Commands:"
      COMMANDS.each { |name, command| @output.puts "  #{name.ljust(17)}#{command.summary}" }
      @output.puts "  version          Show the version", "", "Run 'awsm COMMAND --help' for a command's options."
    end
  end
end
