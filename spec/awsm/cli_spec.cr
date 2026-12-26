require "../spec_helper"

private EMPTY_COMPONENT = Bytes[0x00, 0x61, 0x73, 0x6d, 0x0d, 0x00, 0x01, 0x00]

describe Awsm::CLI do
  it "prints help" do
    {"help", "-h", "--help"}.each do |name|
      result = awsm(name)
      result.code.should eq 0
      result.output.should contain "Usage: awsm COMMAND"
      Awsm::CLI::COMMANDS.each_key { |name| result.output.should contain name }
    end
    awsm([] of String).output.should contain "Usage: awsm COMMAND"
  end

  it "prints the version" do
    awsm("version").should eq Outcome.new(0, "awsm #{Awsm::VERSION}\n", "")
    awsm("--version").should eq Outcome.new(0, "awsm #{Awsm::VERSION}\n", "")
  end

  it "prints help for every command" do
    Awsm::CLI::COMMANDS.each_key do |name|
      result = awsm(name, "--help")
      result.code.should eq 0
      result.output.should start_with "Usage: awsm #{name}"
      result.error.should eq ""
    end
  end

  it "exits with 2 and explains wrong usage" do
    {
      ["bogus"]                                   => "unknown command: bogus",
      ["--bogus"]                                 => "unknown option: --bogus",
      ["run", "--bogus"]                          => "unknown option: --bogus",
      ["validate"]                                => "no input file given",
      ["validate", "a", "b"]                      => "unexpected argument: b",
      ["run", "--env"]                            => "--env needs a value",
      ["run", "--env", "=x", "a"]                 => "--env needs NAME or NAME=VALUE",
      ["run", "--fuel", "x", "a"]                 => "--fuel needs a number",
      ["run", "--tcp-listen", "x", "a"]           => "--tcp-listen needs HOST:PORT",
      ["run", "--timeout", "-1", "a"]             => "--timeout needs a number of seconds",
      ["run", "--timeout", "nan", "a"]            => "--timeout needs a number of seconds",
      ["serve", "--max-total-memory", "0", "a"]   => "--max-total-memory needs a positive number",
      ["serve", "--max-connections", "none", "a"] => "--max-connections needs a positive number",
      ["serve", "--min-rate", "slow", "a"]        => "--min-rate needs a positive number",
      ["run", "--max-resources", "0", "a"]        => "--max-resources needs a positive number",
      ["run", "--max-memory", "0", "a"]           => "--max-memory needs a number from 1 to 4096",
      ["serve", "--addr", "x", "a"]               => "--addr needs IP:PORT",
    }.each do |args, message|
      result = awsm(args)
      result.code.should eq 2
      result.output.should eq ""
      result.error.should start_with "Error: #{message}\n"
    end
  end

  it "exits with 1 for files it cannot read" do
    result = awsm("validate", "/nonexistent.wasm")
    result.code.should eq 1
    result.error.should contain "No such file"
    awsm("validate", Dir.tempdir).code.should eq 1
  end

  it "logs to stderr when asked to" do
    with_module("(module)") do |path|
      File.write(path, "not wasm")
      awsm("validate", path).error.should eq "Error: #{path} is neither WebAssembly binary nor text\n"
      result = awsm("-vvv", "validate", path)
      result.output.should eq ""
      result.error.should contain "Awsm::Error::Base"
    end
  end

  describe "validate" do
    it "accepts valid modules and components" do
      with_module("(module (func))") do |path|
        awsm("validate", path).should eq Outcome.new(0, "#{path} is valid\n", "")
        awsm("validate", "-i", path).code.should eq 0
        File.write(path, EMPTY_COMPONENT)
        awsm("validate", path).should eq Outcome.new(0, "#{path} is valid\n", "")
      end
    end

    it "rejects invalid modules and components" do
      with_module("(module (func (result i32) i64.const 1))") do |path|
        result = awsm("validate", path)
        result.code.should eq 1
        result.output.should eq ""
        result.error.should start_with "Error: "

        # Exports a type that does not exist.
        File.open(path, "w") do |io|
          io.write(EMPTY_COMPONENT)
          io.write(Bytes[11, 10, 1, 0, 4, 't'.ord, 'e'.ord, 's'.ord, 't'.ord, 3, 99, 0])
        end
        result = awsm("validate", path)
        result.code.should eq 1
        result.error.should start_with "Error: "
      end
    end
  end

  it "inspects modules and components" do
    wat = %[(module (import "env" "log" (func (param i32))) (memory 1) (export "memory" (memory 0)))]
    with_module(wat) do |path|
      result = awsm("inspect", path)
      result.code.should eq 0
      result.output.should eq <<-TEXT
        core module
        imports: 1
          env.log: function
        exports: 1
          memory: memory
        functions: 0
        memories: 1
        tables: 0
        globals: 0

        TEXT

      File.write(path, EMPTY_COMPONENT)
      awsm("inspect", path).output.should start_with "component\nimports: 0\n"
      awsm("parse-component", path).output.should contain "core modules: 0\n"
    end
  end

  it "converts between text and binary" do
    with_directory do |directory|
      wat = File.join(directory, "add.wat")
      File.write(wat, %[(module (func (param i32 i32) (result i32) local.get 0 local.get 1 i32.add) (export "add" (func 0)))])
      wasm = File.join(directory, "add.wasm")
      awsm("assemble", wat).should eq Outcome.new(0, "Wrote #{wasm} (#{File.size(wasm)} bytes)\n", "")
      awsm("run", "--invoke", "add", wasm, "2", "3").output.should eq "5\n"

      text = awsm("disassemble", wasm, "-o", "-").output
      text.should contain "i32.add"
      File.write(wat, text)
      awsm("assemble", wat, "-o", wasm).code.should eq 0
      awsm("disassemble", "-o", "-", wasm).output.should eq text
      # That is what somebody wrote.
      awsm("disassemble", wasm).should eq Outcome.new(1, "", "Error: #{wat} exists. To replace it, name it with -o\n")
      File.read(wat).should eq text
      awsm("disassemble", wasm, "-o", wat).code.should eq 0

      awsm("compile", wasm).code.should eq 0
      File.read(File.join(directory, "add_compiled.wasm")).should eq File.read(wasm)

      awsm("component-new", wasm).code.should eq 0
      component = File.join(directory, "add_component.wasm")
      awsm("parse-component", component).output.should contain "core modules: 1\n"
      awsm("disassemble", component, "-o", "-").output.should contain "(core module"
    end
  end

  it "makes components of modules that say for which world they are" do
    with_directory do |directory|
      world = Awsm::Component::WIT.parse("package a:b; world w { export run: func() -> u32; }").world
      mod = Awsm::Text::Parser.parse(%[(module (import "old" "get" (func $get (result i32))) (func (export "run") (result i32) call $get))])
      mod.custom_sections << Awsm::AST::CustomSection.new("component-type", Awsm::Component::WIT::ModuleMetadata.encode(world))
      core = File.join(directory, "core.wasm")
      File.write(core, Awsm::Binary::Encoder.encode(mod))
      awsm("component-new", core).error.should contain "imports `get` from `old`"

      other = Awsm::Text::Parser.parse(%[(module (func (export "get") (result i32) i32.const 7))])
      adapter = File.join(directory, "old.v1.wasm")
      File.write(adapter, Awsm::Binary::Encoder.encode(other))
      awsm("component-new", core, "--adapt", adapter).code.should eq 0
      awsm("component-new", core, "--adapt=old=#{adapter}").code.should eq 0
      component = File.join(directory, "core_component.wasm")
      awsm("parse-wit", component).output.should contain "export run: func() -> u32"
      awsm("component-new", adapter, "--adapt", adapter).error.should contain "does not say for which world"
    end
  end

  it "formats WIT" do
    with_directory do |directory|
      path = File.join(directory, "math.wit")
      File.write(path, "package test:math@1.0.0;\ninterface math { add: func(a: u32,b: u32)->u32; }")
      result = awsm("parse-wit", path)
      result.code.should eq 0
      result.output.should contain "package test:math@1.0.0;"
      result.output.should contain "add: func(a: u32, b: u32) -> u32;"

      target = File.join(directory, "out.wit")
      awsm("parse-wit", path, "-o", target).code.should eq 0
      File.read(target).strip.should eq result.output.strip

      File.write(path, "interface {")
      awsm("parse-wit", path).code.should eq 1
    end
  end

  it "prints the WIT of a component" do
    with_directory do |directory|
      path = File.join(directory, "math.wasm")
      package = Awsm::Component::WIT.parse("package test:math; interface math { add: func(a: u32, b: u32) -> u32; }").root
      File.write(path, Awsm::Component::WIT::Encoder.encode(package))
      awsm("parse-wit", path).output.should contain "interface math {\n  add: func(a: u32, b: u32) -> u32;\n}"
    end
  end
end
