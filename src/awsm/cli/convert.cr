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

    # That may be what the binary was made from, by hand.
    protected def default_target : String
      target = renamed(".wasm", ".wat")
      raise Error::Base.new("#{target} exists. To replace it, name it with -o") if File.exists?(target)
      target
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

    protected def define(parser : OptionParser) : Nil
      super
      define_proposals(parser)
    end

    protected def name : String
      "compile"
    end

    protected def default_target : String
      renamed(".wasm", "_compiled.wasm")
    end

    protected def convert(source : Source) : Bytes
      case valid = validate(source)
      in AST::Module               then Binary::Encoder.encode(valid)
      in Component::AST::Component then Component::Binary::Encoder.encode(valid)
      end
    end
  end

  # :nodoc:
  class ComponentNew < Convert
    @adapters = {} of String => String

    def self.summary : String
      "Make a component from a core module"
    end

    protected def define(parser : OptionParser) : Nil
      super
      parser.on("--adapt=FILE", "A module that provides what is imported from one named like FILE up to the first dot; or NAME=FILE") do |argument|
        name, separator, path = argument.partition('=')
        separator.empty? ? (@adapters[File.basename(argument).partition('.').first] = argument) : (@adapters[name] = path)
      end
      parser.separator
      parser.separator "A module with metadata of the world that it was written for, as guest bindings"
      parser.separator "embed it, gets the imports and exports of that world. Any other is only wrapped."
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
      return Component::WIT::Componentizer.componentize(source.binary, adapters) if Component::WIT::Componentizer.metadata?(mod)
      raise Error::Base.new("#{file} does not say for which world it was written, so adapters are of no use") unless @adapters.empty?
      component = Component::AST::Component.new([Component::AST::CoreModule.new(source.binary, mod)] of Component::AST::Definition)
      Component::Binary::Encoder.encode(component)
    end

    private def adapters : Hash(String, Bytes)
      @adapters.transform_values { |path| File.open(path, &.getb_to_end) }
    end
  end
end
