require "spec"

# `crystal spec -Dmt` spreads the fibers of the specs over several threads.
{% if flag?(:mt) %}
  Fiber::ExecutionContext.default.resize(4)
{% end %}

require "file_utils"
require "../src/awsm-cli"

record Outcome, code : Int32, output : String, error : String

# Runs the CLI in process and captures everything it prints.
def awsm(*args : String, input : String = "") : Outcome
  awsm(args.to_a, input)
end

# :ditto:
def awsm(args : Array(String), input : String = "") : Outcome
  output, error = IO::Memory.new, IO::Memory.new
  code = Awsm::CLI.new(output, error, IO::Memory.new(input)).run(args)
  Outcome.new(code, output.to_s, error.to_s)
end

# Yields an empty directory that is deleted afterwards.
def with_directory(& : String ->) : Nil
  directory = File.tempname("awsm-cli")
  Dir.mkdir(directory)
  begin
    yield directory
  ensure
    FileUtils.rm_rf(directory)
  end
end

# Writes a WAT module as binary and yields its path.
def with_module(wat : String, name : String = "program.wasm", & : String ->) : Nil
  with_directory do |directory|
    path = File.join(directory, name)
    File.write(path, Awsm::Binary::Encoder.encode(Awsm::Text::Parser.parse(wat)))
    yield path
  end
end
