class Awsm::CLI
  # :nodoc:
  class ParseWIT < Command
    @target : String?

    def self.summary : String
      "Print a WIT file formatted, or the WIT of a component"
    end

    protected def usage : String
      "parse-wit [OPTIONS] FILE"
    end

    protected def define(parser : OptionParser) : Nil
      parser.on("-o FILE", "--output=FILE", "Write to FILE instead of stdout") { |path| @target = path }
    end

    protected def execute(arguments : Array(String)) : Int32
      input = read_input
      text = if input.size >= 4 && input[0, 4] == "\0asm".to_slice
               Component::WIT::Printer.print(Component::WIT::Decoder.decode(input))
             else
               Component::WIT::Printer.print(Component::WIT::Parser.parse(String.new(input), file))
             end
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
