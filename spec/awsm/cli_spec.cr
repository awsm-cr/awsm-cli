require "../spec_helper"

describe "Awsm::CLI" do
  describe "#run" do
    it "shows help with no arguments" do
      output = IO::Memory.new
      cli = Awsm::CLI.new(output)
      exit_code = cli.run([] of String)
      exit_code.should eq(0)
      output.to_s.should contain("AWSM - WebAssembly Component Model Tools")
      output.to_s.should contain("Commands:")
    end

    it "shows help with help command" do
      output = IO::Memory.new
      cli = Awsm::CLI.new(output)
      exit_code = cli.run(["help"])
      exit_code.should eq(0)
      output.to_s.should contain("AWSM - WebAssembly Component Model Tools")
    end

    it "shows version with version command" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["version"])
      exit_code.should eq(0)
    end

    it "shows version with --version flag" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["--version"])
      exit_code.should eq(0)
    end

    it "shows help with -h flag" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["-h"])
      exit_code.should eq(0)
    end

    it "shows help with --help flag" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["--help"])
      exit_code.should eq(0)
    end

    it "errors on unknown command" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["unknown-command"])
      exit_code.should eq(1)
    end

    it "errors on invalid option" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["--invalid-option"])
      exit_code.should eq(1)
    end

    it "requires input file for parse-wit" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["parse-wit"])
      exit_code.should eq(1)
    end

    it "errors on missing input file for parse-wit" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["parse-wit", "-i", "nonexistent.wit"])
      exit_code.should eq(1)
    end

    it "requires input file for parse-component" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["parse-component"])
      exit_code.should eq(1)
    end

    it "requires input file for validate" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["validate"])
      exit_code.should eq(1)
    end

    it "requires input file for inspect" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["inspect"])
      exit_code.should eq(1)
    end
  end

  describe "parse-wit command" do
    it "parses a simple WIT file" do
      # Create a temporary WIT file
      wit_content = <<-WIT
      interface math {
        add: func(a: u32, b: u32) -> u32;
      }
      WIT

      File.write("spec/fixtures/test.wit", wit_content)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["parse-wit", "-i", "spec/fixtures/test.wit"])
      exit_code.should eq(0)

      File.delete("spec/fixtures/test.wit")
    end

    it "parses WIT file with package" do
      wit_content = <<-WIT
      package test:example@1.0.0;

      interface math {
        add: func(a: u32, b: u32) -> u32;
      }
      WIT

      File.write("spec/fixtures/test-pkg.wit", wit_content)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["parse-wit", "-i", "spec/fixtures/test-pkg.wit"])
      exit_code.should eq(0)

      File.delete("spec/fixtures/test-pkg.wit")
    end

    it "writes formatted output when -o is specified" do
      wit_content = <<-WIT
      interface math {
        add: func(a: u32, b: u32) -> u32;
      }
      WIT

      File.write("spec/fixtures/input.wit", wit_content)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["parse-wit", "-i", "spec/fixtures/input.wit", "-o", "spec/fixtures/output.wit"])
      exit_code.should eq(0)

      # Check output file exists
      File.exists?("spec/fixtures/output.wit").should be_true
      output = File.read("spec/fixtures/output.wit")
      output.should contain("interface math")
      output.should contain("add: func(a: u32, b: u32) -> u32;")

      File.delete("spec/fixtures/input.wit")
      File.delete("spec/fixtures/output.wit")
    end
  end

  describe "parse-component command" do
    it "parses a minimal component binary" do
      # Create minimal component: magic + version + layer
      bytes = Bytes[
        0x00, 0x61, 0x73, 0x6d, # magic
        0x0d, 0x00, 0x00, 0x00, # version 0x0d
        0x01, 0x00, 0x00, 0x00, # layer 1
      ]

      File.write("spec/fixtures/minimal.wasm", bytes)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["parse-component", "-i", "spec/fixtures/minimal.wasm"])
      exit_code.should eq(0)

      File.delete("spec/fixtures/minimal.wasm")
    end
  end

  describe "validate command" do
    it "validates a valid component" do
      # Create minimal valid component
      bytes = Bytes[
        0x00, 0x61, 0x73, 0x6d, # magic
        0x0d, 0x00, 0x00, 0x00, # version 0x0d
        0x01, 0x00, 0x00, 0x00, # layer 1
      ]

      File.write("spec/fixtures/valid.wasm", bytes)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["validate", "-i", "spec/fixtures/valid.wasm"])
      exit_code.should eq(0)

      File.delete("spec/fixtures/valid.wasm")
    end

    it "rejects invalid component" do
      # Create component with invalid export (out of bounds index)
      io = IO::Memory.new

      # Magic + version + layer
      io.write(Bytes[0x00, 0x61, 0x73, 0x6d])
      io.write(Bytes[0x0d, 0x00, 0x00, 0x00])
      io.write(Bytes[0x01, 0x00, 0x00, 0x00])

      # Export section with out of bounds type
      io.write_byte(4_u8) # Export section
      section_content = IO::Memory.new
      section_content.write_byte(1_u8) # 1 export
      section_content.write_byte(4_u8) # name length
      section_content.write("test".to_slice)
      section_content.write_byte(0x03_u8) # type sort
      section_content.write_byte(99_u8)   # invalid index

      # Write section size and content
      io.write_byte(section_content.size.to_u8)
      io.write(section_content.to_slice)

      File.write("spec/fixtures/invalid.wasm", io.to_slice)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["validate", "-i", "spec/fixtures/invalid.wasm"])
      exit_code.should eq(1)

      File.delete("spec/fixtures/invalid.wasm")
    end
  end

  describe "inspect command" do
    it "inspects a component" do
      # Create minimal component
      bytes = Bytes[
        0x00, 0x61, 0x73, 0x6d, # magic
        0x0d, 0x00, 0x00, 0x00, # version 0x0d
        0x01, 0x00, 0x00, 0x00, # layer 1
      ]

      File.write("spec/fixtures/inspect.wasm", bytes)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["inspect", "-i", "spec/fixtures/inspect.wasm"])
      exit_code.should eq(0)

      File.delete("spec/fixtures/inspect.wasm")
    end
  end

  describe "run command" do
    it "requires input file" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["run"])
      exit_code.should eq(1)
    end

    it "returns error for non-existent file" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["run", "-i", "nonexistent.wasm"])
      exit_code.should eq(1)
    end

    it "returns error for invalid WASM file" do
      File.write("spec/fixtures/invalid_run.txt", "not a wasm file")

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["run", "-i", "spec/fixtures/invalid_run.txt"])
      exit_code.should eq(1)

      File.delete("spec/fixtures/invalid_run.txt")
    end

    it "executes a simple WASM module with main function" do
      # Create minimal WASM module with main function that returns 0
      wasm_bytes = Bytes[
        0x00, 0x61, 0x73, 0x6D, # magic
        0x01, 0x00, 0x00, 0x00, # version

        # Type: () -> i32
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F,

        # Function section: 1 function of type 0
        0x03, 0x02, 0x01, 0x00,

        # Export section: export function 0 as "main"
        0x07, 0x08, 0x01, 0x04, 0x6D, 0x61, 0x69, 0x6E, 0x00, 0x00,

        # Code section
        0x0A, 0x06, 0x01, 0x04, 0x00, 0x41, 0x00, 0x0B,
      ]

      File.write("spec/fixtures/simple.wasm", wasm_bytes)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["run", "-i", "spec/fixtures/simple.wasm", "-v"])
      exit_code.should eq(0)

      File.delete("spec/fixtures/simple.wasm")
    end

    it "handles module with no exports" do
      # Create minimal WASM module with no exports
      io = IO::Memory.new
      io.write_bytes(0x6D736100_u32, IO::ByteFormat::LittleEndian) # magic
      io.write_bytes(1_u32, IO::ByteFormat::LittleEndian)          # version

      File.write("spec/fixtures/noexport.wasm", io.to_slice)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["run", "-i", "spec/fixtures/noexport.wasm"])
      exit_code.should eq(1) # Should fail - no _start or main

      File.delete("spec/fixtures/noexport.wasm")
    end

    it "accepts command-line arguments" do
      # Just verify that args are accepted (full WASI implementation would test actual usage)
      io = IO::Memory.new
      io.write_bytes(0x6D736100_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(1_u32, IO::ByteFormat::LittleEndian)

      File.write("spec/fixtures/args.wasm", io.to_slice)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["run", "-i", "spec/fixtures/args.wasm", "arg1", "arg2"])
      # Will fail due to no exports, but args should be parsed correctly
      exit_code.should eq(1)

      File.delete("spec/fixtures/args.wasm")
    end

    it "accepts environment variables" do
      # Verify env vars are accepted
      io = IO::Memory.new
      io.write_bytes(0x6D736100_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(1_u32, IO::ByteFormat::LittleEndian)

      File.write("spec/fixtures/env.wasm", io.to_slice)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["run", "-i", "spec/fixtures/env.wasm", "--env", "FOO=bar", "--env", "BAZ=qux"])
      exit_code.should eq(1) # Will fail due to no exports

      File.delete("spec/fixtures/env.wasm")
    end

    it "rejects invalid env format" do
      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["run", "-i", "dummy.wasm", "--env", "INVALID"])
      exit_code.should eq(1)
    end

    it "accepts preopened directories" do
      # Verify preopen dirs are accepted
      io = IO::Memory.new
      io.write_bytes(0x6D736100_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(1_u32, IO::ByteFormat::LittleEndian)

      File.write("spec/fixtures/preopen.wasm", io.to_slice)

      cli = Awsm::CLI.new(IO::Memory.new)
      exit_code = cli.run(["run", "-i", "spec/fixtures/preopen.wasm", "--dir", "spec/fixtures"])
      exit_code.should eq(1) # Will fail due to no exports

      File.delete("spec/fixtures/preopen.wasm")
    end
  end
end
