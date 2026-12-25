require "awsm-debug"
require "./printable"

class Awsm::CLI
  # :nodoc:
  # Shows where in a program a trap happened, with source lines if the program has
  # debug information.
  class Backtrace
    # Frames shown at most.
    MAX_FRAMES = 32

    def initialize
      @sources = {} of AST::Module => Bytes?
      @sources.compare_by_identity
    end

    # Adds a module of the program, with its binary form if there is one.
    def add(mod : AST::Module, bytes : Bytes?) : Nil
      @sources[mod] = bytes
    end

    # Adds all modules inside a component.
    def add(component : Component::AST::Component) : Nil
      component.definitions.each do |definition|
        case definition
        when Component::AST::CoreModule then add(definition.module, definition.bytes)
        when Component::AST::Component  then add(definition)
        end
      end
    end

    # A line for each call, innermost first, or nil if none is known.
    def describe(trap : Error::Trap) : String?
      return nil if trap.frames.empty?
      symbolizers = {} of AST::Module => Debug::Symbolizer
      symbolizers.compare_by_identity
      lines = trap.frames.first(MAX_FRAMES).flat_map do |frame|
        symbolizer = symbolizers[frame.module] ||= symbolizer(frame.module)
        symbolizer.frames(frame.function, symbolizer.offset(frame.function, frame.position))
      end
      hidden = trap.frames.size - MAX_FRAMES
      text = lines.join('\n') { |line| "  #{Printable.line(line.to_s)}" }
      hidden > 0 ? "#{text}\n  and #{hidden} more" : text
    end

    private def symbolizer(mod : AST::Module) : Debug::Symbolizer
      bytes = @sources[mod]?
      bytes ? Debug::Symbolizer.new(bytes) : Debug::Symbolizer.new(mod)
    end
  end
end
