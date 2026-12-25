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

    protected abstract def convert(source : Source) : Bytes

    protected def execute(arguments : Array(String)) : Int32
      result = convert(read_source)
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
  end

  # :nodoc:
  class Assemble < Convert
    def self.summary : String
      "Convert a core module or component from text (.wat) to binary (.wasm)"
    end

    protected def name : String
      "assemble"
    end

    protected def default_target : String
      renamed(".wat", ".wasm")
    end

    protected def convert(source : Source) : Bytes
      source.binary
    end
  end

  # :nodoc:
  class Disassemble < Convert
    def self.summary : String
      "Convert a core module or component from binary (.wasm) to text (.wat)"
    end

    protected def name : String
      "disassemble"
    end

    protected def default_target : String
      renamed(".wasm", ".wat")
    end

    protected def convert(source : Source) : Bytes
      text = source.component? ? Component::Text::Printer.print(source.component) : Text::Printer.print(source.core_module)
      "#{text}\n".to_slice
    end
  end

  # :nodoc:
  class Compile < Convert
    def self.summary : String
      "Validate a core module or component and re-encode it"
    end

    protected def name : String
      "compile"
    end

    protected def default_target : String
      renamed(".wasm", "_compiled.wasm")
    end

    protected def convert(source : Source) : Bytes
      if source.component?
        component = source.component
        Component::Validator.validate(component)
        Component::Binary::Encoder.encode(component)
      else
        mod = source.core_module
        Validation::Validator.validate(mod)
        Binary::Encoder.encode(mod)
      end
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

    protected def convert(source : Source) : Bytes
      mod = source.core_module
      Validation::Validator.validate(mod)
      component = Component::AST::Component.new([Component::AST::CoreModule.new(source.binary, mod)] of Component::AST::Definition)
      Component::Binary::Encoder.encode(component)
    end
  end
end
