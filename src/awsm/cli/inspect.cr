class Awsm::CLI
  # :nodoc:
  class Validate < Command
    def self.summary : String
      "Check a core module or component"
    end

    protected def usage : String
      "validate FILE"
    end

    protected def execute(arguments : Array(String)) : Int32
      bytes = read_input
      if Kind.of(bytes).component?
        validator = Component::Validator.new(Component::Binary::Parser.new(bytes).parse)
        unless validator.validate
          validator.errors.each { |error| @error.puts "Error: #{error}" }
          return FAILURE
        end
      else
        Validation::Validator.validate(Binary::Parser.parse(bytes))
      end
      @output.puts "#{file} is valid"
      0
    end
  end

  # :nodoc:
  class Inspect < Command
    def self.summary : String
      "List what a core module or component imports, exports and contains"
    end

    protected def usage : String
      "inspect FILE"
    end

    protected def execute(arguments : Array(String)) : Int32
      bytes = read_input
      Kind.of(bytes).component? ? describe(Component::Binary::Parser.new(bytes).parse) : describe(Binary::Parser.parse(bytes))
      0
    end

    private def describe(mod : AST::Module) : Nil
      @output.puts "core module"
      list("imports", mod.imports.map { |import| "#{import.module_name}.#{import.name}: #{import.kind.to_s.downcase}" })
      list("exports", mod.exports.map { |export| "#{export.name}: #{export.kind.to_s.downcase}" })
      @output.puts "functions: #{mod.functions.size}", "memories: #{mod.memories.size}",
        "tables: #{mod.tables.size}", "globals: #{mod.globals.size}"
    end

    private def describe(component : Component::ComponentAST::Component) : Nil
      @output.puts "component"
      list("imports", component.imports.map { |import| "#{import.name}: #{label(import.descriptor)}" })
      list("exports", component.exports.map { |export| "#{export.name}: #{label(export.descriptor)}" })
      list("types", component.types.map { |type| label(type.definition) })
      list("instances", component.instances.map { |instance| label(instance.instantiation) })
      list("canonical functions", component.canonicals.map { |canonical| label(canonical.definition) })
    end

    private def list(title : String, items : Array(String)) : Nil
      @output.puts "#{title}: #{items.size}"
      items.each { |item| @output.puts "  #{item}" }
    end

    private def label(node) : String
      node.class.name.split("::").last
    end
  end

  # :nodoc:
  class ParseComponent < Command
    def self.summary : String
      "Decode a component and count its sections"
    end

    protected def usage : String
      "parse-component FILE"
    end

    protected def execute(arguments : Array(String)) : Int32
      component = Component::Binary::Parser.new(read_input).parse
      {% for section in %w(core_modules core_instances core_types components instances aliases types canonicals imports exports values) %}
        @output.puts {{section.gsub(/_/, " ") + ": "}} + component.{{section.id}}.size.to_s
      {% end %}
      @output.puts "start: #{component.start ? "yes" : "no"}"
      0
    end
  end
end
