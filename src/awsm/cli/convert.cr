class Awsm::CLI
  # :nodoc:
  # Commands that turn one file into another.
  abstract class Convert < Command
    @target : String?

    protected def usage : String
      "#{name} [OPTIONS] FILE"
    end

    protected def define(parser : OptionParser) : Nil
      parser.on("-o FILE", "--output=FILE", "Where to write the result, - for stdout") { |path| @target = path }
    end

    protected abstract def name : String

    # Where to write when no output file is given.
    protected abstract def default_target : String

    protected abstract def convert(input : Bytes) : Bytes

    protected def execute(arguments : Array(String)) : Int32
      result = convert(read_input)
      target = @target || default_target
      if target == "-"
        @output.write(result)
      else
        File.write(target, result)
        @output.puts "Wrote #{target} (#{result.size} bytes)"
      end
      0
    end

    protected def renamed(extension : String, replacement : String) : String
      "#{file.rchop(extension)}#{replacement}"
    end

    protected def parse_module(input : Bytes) : AST::Module
      raise Error::Base.new("#{file} is a component, not a core module") if Kind.of(input).component?
      Binary::Parser.parse(input)
    end
  end

  # :nodoc:
  class Assemble < Convert
    def self.summary : String
      "Convert a core module from text (.wat) to binary (.wasm)"
    end

    protected def name : String
      "assemble"
    end

    protected def default_target : String
      renamed(".wat", ".wasm")
    end

    protected def convert(input : Bytes) : Bytes
      Binary::Encoder.encode(Text::Parser.parse(String.new(input)))
    end
  end

  # :nodoc:
  class Disassemble < Convert
    def self.summary : String
      "Convert a core module from binary (.wasm) to text (.wat)"
    end

    protected def name : String
      "disassemble"
    end

    protected def default_target : String
      renamed(".wasm", ".wat")
    end

    protected def convert(input : Bytes) : Bytes
      Text::Printer.print(parse_module(input)).to_slice
    end
  end

  # :nodoc:
  class Compile < Convert
    def self.summary : String
      "Validate a core module and re-encode it"
    end

    protected def name : String
      "compile"
    end

    protected def default_target : String
      renamed(".wasm", "_compiled.wasm")
    end

    protected def convert(input : Bytes) : Bytes
      mod = parse_module(input)
      Validation::Validator.validate(mod)
      Binary::Encoder.encode(mod)
    end
  end

  # :nodoc:
  class ComponentNew < Convert
    def self.summary : String
      "Wrap a core module in a component that only contains it"
    end

    protected def name : String
      "component-new"
    end

    protected def default_target : String
      renamed(".wasm", "_component.wasm")
    end

    protected def convert(input : Bytes) : Bytes
      mod = parse_module(input)
      Validation::Validator.validate(mod)
      component = Component::AST::Component.new([Component::AST::CoreModule.new(input, mod)] of Component::AST::Definition)
      Component::Binary::Encoder.encode(component)
    end
  end
end
