class Awsm::CLI
  # :nodoc:
  class ParseWIT < Command
    @target : String?

    def self.summary : String
      "Check a WIT file and print it formatted"
    end

    protected def usage : String
      "parse-wit [OPTIONS] FILE"
    end

    protected def define(parser : OptionParser) : Nil
      parser.on("-o FILE", "--output=FILE", "Write to FILE instead of stdout") { |path| @target = path }
    end

    protected def execute(arguments : Array(String)) : Int32
      tokens = Component::WIT::Lexer.new(String.new(read_input)).tokenize
      text = Component::WIT::Printer.new.print(Component::WIT::Parser.new(tokens).parse)
      if target = @target
        File.write(target, text)
        @output.puts "Wrote #{target} (#{text.bytesize} bytes)"
      else
        @output.puts text
      end
      0
    end
  end
end
