class Awsm::CLI
  # :nodoc:
  # An input file: a core module or a component, as binary or text.
  class Source
    private MAGIC = "\0asm".to_slice

    getter bytes : Bytes

    @component : Bool

    # *file* is for error messages. Raises `Error::Base` if it cannot be either.
    def initialize(@file : String, @bytes : Bytes)
      @binary = @bytes.size >= 4 && @bytes[0, 4] == MAGIC
      @component = @binary ? binary_component? : text_component?
    end

    def binary? : Bool
      @binary
    end

    def component? : Bool
      @component
    end

    def text : String
      String.new(@bytes)
    end

    # Decodes a core module, without validating it.
    def core_module : AST::Module
      raise Error::Base.new("#{@file} is a component, not a core module") if component?
      binary? ? Binary::Parser.parse(@bytes) : Text::Parser.parse(text, @file, names: true)
    end

    # Decodes a component, without validating it.
    def component : Component::AST::Component
      raise Error::Base.new("#{@file} is a core module, not a component") unless component?
      binary? ? Component::Binary::Parser.parse(@bytes) : Component::Text::Parser.parse(text, @file)
    end

    # The binary form, made from the text if need be.
    def binary : Bytes
      return @bytes if binary?
      component? ? Component::Binary::Encoder.encode(component) : Binary::Encoder.encode(core_module)
    end

    private def binary_component? : Bool
      raise Error::Base.new("#{@file} is cut off") if @bytes.size < 8
      layer = IO::ByteFormat::LittleEndian.decode(UInt16, @bytes[6, 2])
      raise Error::Base.new("unknown WebAssembly layer #{layer}") if layer > 1
      layer == 1
    end

    # Looks at the first two tokens only.
    private def text_component? : Bool
      lexer = Text::Lexer.new(text, @file)
      first = lexer.next_token.kind
      raise not_wasm unless first.left_paren? || first.annotation?
      lexer.next_token.atom?("component")
    rescue Text::ParserError
      raise not_wasm
    end

    private def not_wasm : Error::Base
      Error::Base.new("#{@file} is neither WebAssembly binary nor text")
    end
  end
end
