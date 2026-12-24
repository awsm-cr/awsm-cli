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
        Component::Validator.validate(Component::Binary::Parser.parse(bytes))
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
      Kind.of(bytes).component? ? describe(Component::Binary::Parser.parse(bytes)) : describe(Binary::Parser.parse(bytes))
      0
    end

    private def describe(mod : AST::Module) : Nil
      @output.puts "core module"
      list("imports", mod.imports.map { |import| "#{import.module_name}.#{import.name}: #{import.kind.to_s.downcase}" })
      list("exports", mod.exports.map { |export| "#{export.name}: #{export.kind.to_s.downcase}" })
      @output.puts "functions: #{mod.functions.size}", "memories: #{mod.memories.size}",
        "tables: #{mod.tables.size}", "globals: #{mod.globals.size}"
    end

    private def describe(component : Component::AST::Component) : Nil
      @output.puts "component"
      list("imports", component.imports.map { |import| "#{import.name.name}: #{label(import.type)}" })
      list("exports", component.exports.map { |export| "#{export.name.name}: #{export.target.sort.label}" })
    end

    private def list(title : String, items : Array(String)) : Nil
      @output.puts "#{title}: #{items.size}"
      items.each { |item| @output.puts "  #{item}" }
    end

    private def label(type : Component::AST::ExternType) : String
      type.class.name.split("::").last.rchop("Extern").underscore.gsub('_', ' ')
    end
  end

  # :nodoc:
  class ParseComponent < Command
    def self.summary : String
      "Decode a component and count its definitions"
    end

    protected def usage : String
      "parse-component FILE"
    end

    protected def execute(arguments : Array(String)) : Int32
      component = Component::Binary::Parser.parse(read_input)
      counts = component.definitions.group_by { |definition| kind(definition) }.transform_values(&.size)
      KINDS.each { |kind| @output.puts "#{kind}: #{counts.fetch(kind, 0)}" }
      0
    end

    private KINDS = ["core modules", "core instances", "core types", "components", "instances", "aliases", "types",
                     "canonical functions", "imports", "exports", "values", "start functions", "custom sections"]

    private def kind(definition : Component::AST::Definition) : String
      case definition
      in Component::AST::CoreModule                                          then "core modules"
      in Component::AST::CoreInstantiate, Component::AST::CoreInlineInstance then "core instances"
      in Component::AST::CoreTypeDef                                         then "core types"
      in Component::AST::Component                                           then "components"
      in Component::AST::Instantiate, Component::AST::InlineInstance         then "instances"
      in Component::AST::Alias                                               then "aliases"
      in Component::AST::TypeDef                                             then "types"
      in Component::AST::CanonLift, Component::AST::CoreFuncCanon            then "canonical functions"
      in Component::AST::Import                                              then "imports"
      in Component::AST::Export                                              then "exports"
      in Component::AST::ValueDef                                            then "values"
      in Component::AST::Start                                               then "start functions"
      in Component::AST::CustomSection                                       then "custom sections"
      end
    end
  end
end
