class Awsm::CLI
  # :nodoc:
  # Makes text from a module safe to print to a terminal, which control characters
  # could otherwise make do things, or show something else than is there.
  module Printable
    # Embedding, override and isolation of text direction.
    private DIRECTIONS = {'\u202A'..'\u202E', '\u2066'..'\u2069'}

    # Escapes everything but line breaks and tabs.
    def self.text(text : String?) : String
      escape(text || "") { |char| char.in?('\n', '\t') }
    end

    # Escapes line breaks as well.
    def self.line(text : String) : String
      escape(text) { false }
    end

    private def self.escape(text : String, & : Char -> Bool) : String
      text.scrub.gsub do |char|
        next char unless char.control? || DIRECTIONS.any?(&.includes?(char))
        yield(char) ? char : char.unicode_escape
      end
    end
  end
end
