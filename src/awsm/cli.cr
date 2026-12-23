require "option_parser"
require "log"
require "logit"
require "logit/integrations/crystal_log_adapter"
require "awsm"

# Root namespace for the AWSM WebAssembly runtime and CLI tooling.
#
# ```
# cli = Awsm::CLI.new
# cli.setup_logger
# exit_code = cli.run(["run", "-i", "program.wasm"])
# ```
module Awsm
  # Command-line interface for AWSM WebAssembly and Component Model tools.
  #
  # Supports running core `.wasm` modules and components (`run`), round-trip
  # binary compilation (`compile`), disassembly/assembly between `.wasm` and
  # `.wat` (`disassemble`, `assemble`), wrapping modules into components
  # (`component-new`), and parsing, validating, or inspecting WIT files and
  # component binaries (`parse-wit`, `parse-component`, `validate`, `inspect`).
  #
  # ```
  # output = IO::Memory.new
  # cli = Awsm::CLI.new(output)
  # cli.setup_logger
  # code = cli.run(["help"])
  # puts code # => 0
  # ```
  class CLI
    # Logger bound to `Awsm::CLI`.
    Log = ::Log.for(self)

    # Control-flow exception raised internally when the CLI should terminate
    # early with a specific process exit code (e.g., `--help`, `--version`, or
    # argument validation errors).
    #
    # ```
    # begin
    #   raise Awsm::CLI::EarlyExit.new(0)
    # rescue ex : Awsm::CLI::EarlyExit
    #   puts ex.code # => 0
    # end
    # ```
    # :nodoc:
    class EarlyExit < Exception
      # Process exit status code to return from `CLI#run`.
      getter code : Int32

      # Creates an `EarlyExit` exception carrying the given exit *code*.
      #
      # - *code*: Process exit status code (`0` for success, non-zero for error).
      def initialize(@code : Int32)
      end
    end

    @command : String?
    @input_file : String?
    @output_file : String?
    @log_file : String?
    @otlp_endpoint : String?
    @verbosity : Int32
    @wasm_args : Array(String)
    @env_vars : Hash(String, String)
    @preopen_dirs : Array(String)
    @output : IO

    # Creates a new `CLI` instance.
    #
    # - *output*: Destination `IO` used for user-facing CLI output such as help
    #   text (defaults to `STDOUT`).
    def initialize(@output : IO = STDOUT)
      @command = nil
      @input_file = nil
      @output_file = nil
      @log_file = nil
      @otlp_endpoint = nil
      @verbosity = 0
      @wasm_args = [] of String
      @env_vars = {} of String => String
      @preopen_dirs = [] of String
    end

    # Configures `Logit` structured logging and tracing backends and installs
    # `Logit::Integrations::CrystalLogAdapter` so Crystal's `::Log` routes
    # through `Logit`.
    #
    # Console log verbosity is derived from `-v` flags (`0=Error`, `1=Warn`,
    # `2=Info`, `3=Debug`, `4+=Trace`). When `--log-file` is set, a JSON file
    # backend is attached at `Trace` level. When `--otlp` or the `OTLP_ENDPOINT`
    # environment variable is set, an OTLP exporter is configured.
    def setup_logger
      # Configure Logit for tracing and logging with console and OTLP backends
      # Skip configuration if AWSM_LOG_SILENT is set (used in tests)
      Logit.configure do |config|
        # Map verbosity level: 0=Error, 1=Warn, 2=Info, 3=Debug, 4+=Trace
        level = case @verbosity
                when 0 then Logit::LogLevel::Error
                when 1 then Logit::LogLevel::Warn
                when 2 then Logit::LogLevel::Info
                when 3 then Logit::LogLevel::Debug
                else        Logit::LogLevel::Trace
                end

        # Console output for debugging (respects verbosity level)
        config.console(level)

        # JSON log file output (always TRACE level for complete audit trail)
        if log_path = @log_file
          config.add_backend(Logit::Backend::File.new(
            path: log_path,
            name: "log",
            level: Logit::LogLevel::Trace,
            formatter: Logit::Formatter::JSON.new
          ))
        end

        # OTLP endpoint for distributed tracing (local collector)
        # Priority: --otlp flag > OTLP_ENDPOINT env var > default
        if otlp_endpoint = @otlp_endpoint || ENV["OTLP_ENDPOINT"]?
          config.otlp(
            otlp_endpoint,
            resource_attributes: {
              "service.name"    => "awsm",
              "service.version" => VERSION,
            }
          )
        end
      end

      # Install CrystalLogAdapter to route Crystal's Log through Logit
      Logit::Integrations::CrystalLogAdapter.install
    end

    # Parses *args*, dispatches the requested subcommand, and returns a
    # process-style exit code.
    #
    # Handles `EarlyExit` (returning its `#code`) and rescues unexpected
    # `Exception`s, logging the error and returning `1`.
    #
    # - *args*: Command-line arguments array (typically `ARGV`). Note that
    #   `OptionParser#parse` mutates *args* in place.
    # - Returns: `0` on success, the guest's WASI exit code for `run`, or `1` on
    #   error.
    #
    # ```
    # cli = Awsm::CLI.new
    # cli.setup_logger
    # exit_code = cli.run(["disassemble", "-i", "module.wasm", "-o", "module.wat"])
    # ```
    def run(args : Array(String)) : Int32
      parse_options(args)

      case @command
      when "run"
        return run_wasm
      when "compile"
        compile_module
      when "disassemble"
        disassemble_module
      when "assemble"
        assemble_module
      when "component-new"
        create_component
      when "parse-wit"
        parse_wit
      when "parse-component"
        parse_component
      when "validate"
        validate_component
      when "inspect"
        inspect_component
      when "version"
        Log.info { "AWSM v#{VERSION}" }
        return 0
      when "help", nil
        print_help
        return 0
      else
        Log.error { "Unknown command: #{@command}" }
        print_help
        return 1
      end

      0
    rescue ex : EarlyExit
      ex.code
    rescue ex : Exception
      Log.error { "Error: #{ex.message}" }
      Log.debug { ex.backtrace.join("\n") }
      1
    end

    # Parse command-line options
    private def parse_options(args : Array(String))
      parser = OptionParser.new do |opts|
        opts.banner = "Usage: awsm [command] [options]"

        opts.on("-i FILE", "--input=FILE", "Input file") do |file|
          @input_file = file
        end

        opts.on("-o FILE", "--output=FILE", "Output file") do |file|
          @output_file = file
        end

        opts.on("--env KEY=VALUE", "Set environment variable (for run command)") do |env|
          if env =~ /^([^=]+)=(.*)$/
            @env_vars[$1] = $2
          else
            Log.error { "Invalid env format. Use KEY=VALUE" }
            raise EarlyExit.new(1)
          end
        end

        opts.on("--dir PATH", "Preopen directory (for run command)") do |path|
          @preopen_dirs << path
        end

        opts.on("-v", "--verbose", "Increase verbosity (can be repeated: -v=warn, -vv=info, -vvv=debug, -vvvv=trace)") do
          @verbosity += 1
        end

        opts.on("-l FILE", "--log-file=FILE", "Write JSON logs to file (TRACE level)") do |file|
          @log_file = file
        end

        opts.on("--otlp=URL", "OTLP endpoint for logs and traces") do |url|
          @otlp_endpoint = url
        end

        opts.on("-h", "--help", "Show this help") do
          print_help
          raise EarlyExit.new(0)
        end

        opts.on("--version", "Show version") do
          Log.info { "AWSM v#{VERSION}" }
          raise EarlyExit.new(0)
        end

        opts.invalid_option do |flag|
          Log.error { "#{flag} is not a valid option." }
          print_help
          raise EarlyExit.new(1)
        end
      end

      # Parse options
      parser.parse(args)

      # Get command from remaining args
      if args.size > 0
        @command = args[0]
        # For 'run' command, capture remaining args for the WASM program
        if @command == "run" && args.size > 1
          @wasm_args = args[1..-1]
        end
      end
    end

    # Print help message
    private def print_help
      @output.puts <<-HELP
      AWSM - WebAssembly Component Model Tools

      Commands:
        run                 Execute a WebAssembly module
        compile             Parse and re-encode a WASM module (validates roundtrip)
        disassemble         Convert WASM binary to WAT text format
        assemble            Convert WAT text to WASM binary format
        component-new       Wrap a core WASM module in a component
        parse-wit           Parse a WIT file and display the AST
        parse-component     Parse a component binary
        validate            Validate a component binary
        inspect             Inspect a component and show its structure
        version             Show version information
        help                Show this help message

      Options:
        -i, --input FILE    Input file path
        -o, --output FILE   Output file path (optional)
            --env KEY=VALUE Set environment variable (run command)
            --dir PATH      Preopen directory (run command)
        -v, --verbose       Increase verbosity (repeat for more: -vvvv=trace)
        -l, --log-file FILE Write JSON logs to file (TRACE level)
            --otlp URL      OTLP endpoint for logs and traces
        -h, --help          Show this help message
            --version       Show version information

      Verbosity Levels:
        (none)              Error only (default)
        -v                  Warn
        -vv                 Info
        -vvv                Debug
        -vvvv               Trace (all messages)

      Examples:
        awsm run -i program.wasm arg1 arg2
        awsm run -i program.wasm --env FOO=bar --dir /tmp
        awsm compile -i module.wasm -o module_copy.wasm
        awsm disassemble -i module.wasm -o module.wat
        awsm assemble -i module.wat -o module.wasm
        awsm component-new -i module.wasm -o component.wasm
        awsm parse-wit -i my-interface.wit
        awsm parse-component -i component.wasm
        awsm validate -i component.wasm
        awsm inspect -i component.wasm

      HELP
    end

    # Parse a WIT file
    private def parse_wit
      unless input_file = @input_file
        Log.error { "Input file required (use -i or --input)" }
        raise EarlyExit.new(1)
      end

      unless File.exists?(input_file)
        Log.error { "File not found: #{input_file}" }
        raise EarlyExit.new(1)
      end

      Log.debug { "Parsing WIT file: #{input_file}" }

      # Read and parse WIT file
      wit_content = File.read(input_file)
      lexer = Component::WIT::Lexer.new(wit_content)
      tokens = lexer.tokenize

      Log.debug { "Lexed #{tokens.size} tokens" }

      parser = Component::WIT::Parser.new(tokens)
      doc = parser.parse

      Log.info { "Successfully parsed WIT file" }

      # Print document structure
      if pkg = doc.package
        version_str = pkg.version ? "@#{pkg.version}" : ""
        Log.info { "Package: #{pkg.namespace}:#{pkg.name}#{version_str}" }
      end

      Log.info { "Items: #{doc.items.size}" }
      doc.items.each do |item|
        case item
        when Component::WIT::AST::Interface
          Log.info { "  Interface: #{item.name} (#{item.items.size} items)" }
        when Component::WIT::AST::World
          Log.info { "  World: #{item.name} (#{item.items.size} items)" }
        when Component::WIT::AST::UseStatement
          Log.info { "  Use: #{item.path}" }
        end
      end

      # Write output if specified
      if output_file = @output_file
        printer = Component::WIT::Printer.new
        output = printer.print(doc)
        File.write(output_file, output)
        Log.info { "Wrote formatted WIT to: #{output_file}" }
      end
    end

    # Parse a component binary
    private def parse_component
      unless input_file = @input_file
        Log.error { "Input file required (use -i or --input)" }
        raise EarlyExit.new(1)
      end

      unless File.exists?(input_file)
        Log.error { "File not found: #{input_file}" }
        raise EarlyExit.new(1)
      end

      Log.debug { "Parsing component binary: #{input_file}" }

      # Read and parse component
      bytes = File.read(input_file).to_slice
      parser = Component::Binary::Parser.new(bytes)
      component = parser.parse

      Log.info { "Successfully parsed component binary" }

      # Print component structure
      Log.info { "Sections:" }
      Log.info { "  Core Modules: #{component.core_modules.size}" }
      Log.info { "  Core Instances: #{component.core_instances.size}" }
      Log.info { "  Core Types: #{component.core_types.size}" }
      Log.info { "  Components: #{component.components.size}" }
      Log.info { "  Instances: #{component.instances.size}" }
      Log.info { "  Aliases: #{component.aliases.size}" }
      Log.info { "  Types: #{component.types.size}" }
      Log.info { "  Canonicals: #{component.canonicals.size}" }
      Log.info { "  Start: #{component.start ? "yes" : "no"}" }
      Log.info { "  Imports: #{component.imports.size}" }
      Log.info { "  Exports: #{component.exports.size}" }
      Log.info { "  Values: #{component.values.size}" }
    end

    # Validate a component binary
    private def validate_component
      unless input_file = @input_file
        Log.error { "Input file required (use -i or --input)" }
        raise EarlyExit.new(1)
      end

      unless File.exists?(input_file)
        Log.error { "File not found: #{input_file}" }
        raise EarlyExit.new(1)
      end

      Log.debug { "Validating component: #{input_file}" }

      # Read and parse component
      bytes = File.read(input_file).to_slice
      parser = Component::Binary::Parser.new(bytes)
      component = parser.parse

      # Validate
      validator = Component::Validator.new(component)
      valid = validator.validate

      if valid
        Log.info { "✓ Component is valid" }
      else
        Log.error { "✗ Component has validation errors:" }
        validator.errors.each do |error|
          Log.error { "  - #{error}" }
        end
        raise EarlyExit.new(1)
      end
    end

    # Inspect a component and show detailed structure
    private def inspect_component
      unless input_file = @input_file
        Log.error { "Input file required (use -i or --input)" }
        raise EarlyExit.new(1)
      end

      unless File.exists?(input_file)
        Log.error { "File not found: #{input_file}" }
        raise EarlyExit.new(1)
      end

      Log.info { "Inspecting component: #{input_file}" }

      # Read and parse component
      bytes = File.read(input_file).to_slice
      parser = Component::Binary::Parser.new(bytes)
      component = parser.parse

      # Show detailed information
      Log.info { "Component Structure:" }
      Log.info { "=" * 50 }

      # Imports
      unless component.imports.empty?
        Log.info { "Imports (#{component.imports.size}):" }
        component.imports.each do |import|
          Log.info { "  - #{import.name}: #{import.descriptor.class.name.split("::").last}" }
        end
      end

      # Exports
      unless component.exports.empty?
        Log.info { "Exports (#{component.exports.size}):" }
        component.exports.each do |export|
          Log.info { "  - #{export.name}: #{export.descriptor.class.name.split("::").last}" }
        end
      end

      # Types
      unless component.types.empty?
        Log.info { "Types (#{component.types.size}):" }
        component.types.each_with_index do |type, index|
          Log.info { "  [#{index}] #{type.definition.class.name.split("::").last}" }
        end
      end

      # Instances
      unless component.instances.empty?
        Log.info { "Instances (#{component.instances.size}):" }
        component.instances.each_with_index do |instance, index|
          Log.info { "  [#{index}] #{instance.instantiation.class.name.split("::").last}" }
        end
      end

      # Canonicals
      unless component.canonicals.empty?
        Log.info { "Canonical Functions (#{component.canonicals.size}):" }
        component.canonicals.each_with_index do |canonical, index|
          Log.info { "  [#{index}] #{canonical.definition.class.name.split("::").last}" }
        end
      end

      # Validate
      validator = Component::Validator.new(component)
      valid = validator.validate

      Log.info { "Validation: #{valid ? "✓ Valid" : "✗ Invalid"}" }
      unless valid
        Log.info { "Errors:" }
        validator.errors.each do |error|
          Log.info { "  - #{error}" }
        end
      end
    end

    # Compile command: Parse and re-encode a WASM module (validates roundtrip)
    private def compile_module
      unless input_file = @input_file
        Log.error { "Input file required (use -i or --input)" }
        raise EarlyExit.new(1)
      end

      unless File.exists?(input_file)
        Log.error { "File not found: #{input_file}" }
        raise EarlyExit.new(1)
      end

      # Default output to same name with _compiled suffix
      output_file = @output_file || input_file.sub(/\.wasm$/, "_compiled.wasm")

      Log.debug { "Compiling: #{input_file}" }

      # Read and parse
      original_bytes = File.read(input_file).to_slice
      Log.debug { "  Parsing binary..." }
      module_ast = Binary::Parser.parse(original_bytes, input_file)

      # Re-encode
      Log.debug { "  Re-encoding..." }
      encoded_bytes = Binary::Encoder.encode(module_ast)

      # Verify roundtrip
      if encoded_bytes == original_bytes
        Log.debug { "✓ Roundtrip validation passed (byte-identical)" }
      else
        Log.debug { "⚠ Warning: Re-encoded bytes differ from original" }
        Log.debug { "  Original size: #{original_bytes.size} bytes" }
        Log.debug { "  Encoded size:  #{encoded_bytes.size} bytes" }
      end

      # Write output
      File.write(output_file, encoded_bytes)
      Log.info { "Wrote: #{output_file}" }
      Log.info { "  Size: #{encoded_bytes.size} bytes" }
    end

    # Disassemble command: Convert WASM binary to WAT text
    private def disassemble_module
      unless input_file = @input_file
        Log.error { "Input file required (use -i or --input)" }
        raise EarlyExit.new(1)
      end

      unless File.exists?(input_file)
        Log.error { "File not found: #{input_file}" }
        raise EarlyExit.new(1)
      end

      # Default output to .wat extension
      output_file = @output_file || input_file.sub(/\.wasm$/, ".wat")

      Log.debug { "Disassembling: #{input_file}" }

      # Read and parse binary
      bytes = File.read(input_file).to_slice
      Log.debug { "  Parsing binary..." }
      module_ast = Binary::Parser.parse(bytes, input_file)

      # Print to WAT
      Log.debug { "  Generating WAT..." }
      wat_text = Text::Printer.print(module_ast)

      # Write output
      File.write(output_file, wat_text)
      Log.info { "Wrote: #{output_file}" }
      Log.info { "  Lines: #{wat_text.lines.size}" }
    end

    # Assemble command: Convert WAT text to WASM binary
    private def assemble_module
      unless input_file = @input_file
        Log.error { "Input file required (use -i or --input)" }
        raise EarlyExit.new(1)
      end

      unless File.exists?(input_file)
        Log.error { "File not found: #{input_file}" }
        raise EarlyExit.new(1)
      end

      # Default output to .wasm extension
      output_file = @output_file || input_file.sub(/\.wat$/, ".wasm")

      Log.debug { "Assembling: #{input_file}" }

      # Read and parse WAT
      wat_text = File.read(input_file)
      Log.debug { "  Parsing WAT..." }
      module_ast = Text::Parser.parse(wat_text, input_file)

      # Encode to binary
      Log.debug { "  Encoding binary..." }
      wasm_bytes = Binary::Encoder.encode(module_ast)

      # Write output
      File.write(output_file, wasm_bytes)
      Log.info { "Wrote: #{output_file}" }
      Log.info { "  Size: #{wasm_bytes.size} bytes" }
    end

    # Component-new command: Wrap a core WASM module in a component
    private def create_component
      unless input_file = @input_file
        Log.error { "Input file required (use -i or --input)" }
        raise EarlyExit.new(1)
      end

      unless File.exists?(input_file)
        Log.error { "File not found: #{input_file}" }
        raise EarlyExit.new(1)
      end

      # Default output to _component.wasm suffix
      output_file = @output_file || input_file.sub(/\.wasm$/, "_component.wasm")

      Log.debug { "Creating component from: #{input_file}" }

      # Read the core module
      core_module_bytes = File.read(input_file).to_slice

      # Create a simple component wrapping the core module
      # This is a minimal component with just the core module embedded
      component = Component::ComponentAST::Component.new

      # Add the core module
      component.core_modules << core_module_bytes

      # Encode the component
      Log.debug { "  Encoding component..." }
      component_bytes = Component::Binary::Encoder.encode(component)

      # Write output
      File.write(output_file, component_bytes)
      Log.info { "Wrote: #{output_file}" }
      Log.info { "  Size: #{component_bytes.size} bytes" }
      Log.info { "  Core module size: #{core_module_bytes.size} bytes" }
    end

    # Run a WASM module
    private def run_wasm : Int32
      unless input_file = @input_file
        Log.error { "Input file required (use -i or --input)" }
        return 1
      end

      unless File.exists?(input_file)
        Log.error { "File not found: #{input_file}" }
        return 1
      end

      Log.debug { "Running WASM module: #{input_file}" }

      # Read WASM file
      bytes = File.read(input_file).to_slice

      # Check magic number to determine if it's a core module or component
      if bytes.size < 4
        Log.error { "Invalid WASM file (too small)" }
        return 1
      end

      # Both core modules and components start with the WASM magic number
      unless bytes[0] == 0x00 && bytes[1] == 0x61 && bytes[2] == 0x73 && bytes[3] == 0x6D
        Log.error { "Invalid WASM magic number" }
        return 1
      end

      # Check if this is a component or core module
      # Core module v1: bytes[4..7] = 0x01 0x00 0x00 0x00 (little-endian u32 version)
      # Component: bytes[4] = layer byte (0x01 or 0x0d), followed by sections
      # We can distinguish by checking if bytes[5..7] are all zeros
      is_core_v1 = bytes.size >= 8 &&
                   bytes[4] == 0x01 &&
                   bytes[5] == 0x00 &&
                   bytes[6] == 0x00 &&
                   bytes[7] == 0x00

      is_component = !is_core_v1 && bytes.size >= 5 && (bytes[4] == 0x01 || bytes[4] == 0x0d)

      if is_component
        Log.debug { "Detected component format" }
        return run_component(bytes)
      else
        Log.debug { "Detected core module format" }
        return run_core_module(bytes)
      end
    end

    # Run a core WASM module with WASI Preview 1
    private def run_core_module(bytes : Bytes) : Int32
      # Create WASI context with args, env, and preopens
      wasi = WASI::Context.new(
        args: @wasm_args.empty? ? nil : @wasm_args,
        env: @env_vars.empty? ? nil : @env_vars,
        preopen_dirs: @preopen_dirs.empty? ? nil : @preopen_dirs
      )

      Log.debug { "WASI context created with:" }
      Log.debug { "  Args: #{@wasm_args.inspect}" } unless @wasm_args.empty?
      Log.debug { "  Env vars: #{@env_vars.size}" } unless @env_vars.empty?
      Log.debug { "  Preopens: #{@preopen_dirs.inspect}" } unless @preopen_dirs.empty?

      # Parse and execute core module
      begin
        ast_module = Binary::Parser.parse(bytes, @input_file)

        Log.debug { "Parsed core WASM module" }

        # Create store and linker
        store = Runtime::Store.new
        linker = Runtime::Linker.new

        # Register WASI functions
        setup_wasi_imports(linker, wasi, store)

        # Instantiate module
        instance = linker.instantiate(store, ast_module)

        Log.debug { "Module instantiated" }

        # Look for _start export (WASI entry point)
        begin
          Log.debug { "Calling _start function" }
          instance.call("_start", [] of Runtime::Value)
          Log.debug { "Execution completed successfully" }
          return 0
        rescue ex : KeyError
          # No _start, try main
          begin
            Log.debug { "Calling main function" }
            results = instance.call("main", [] of Runtime::Value)
            # If main returns an i32, use it as exit code
            if results.size > 0 && results[0].i32?
              return results[0].as_i32
            end
            return 0
          rescue ex2 : KeyError
            Log.error { "No _start or main export found" }
            return 1
          end
        end
      rescue ex : WASI::CLI::ExitException
        # WASI exit was called
        return ex.code
      rescue ex : Exception
        Log.error { "Error executing WASM module: #{ex.message}" }
        Log.debug { ex.backtrace.join("\n") }
        return 1
      end
    end

    # Run a WASM component with WASI Preview 2
    # Setup WASI Preview 2 imports as host functions
    # This binds the Preview 2 context to the core module
    private def setup_preview2_imports(linker : Runtime::Linker, store : Runtime::Store, wasi : WASI::Preview2::Context)
      # For now, we don't have any Preview 2 imports to bind
      # Core modules inside components don't directly import WASI Preview 2 interfaces
      # Instead, the component layer handles the canonical ABI
      # So for a simple wrapped module with no imports, this is a no-op

      # When we have proper canonical ABI adapters, we'll bind:
      # - Memory allocation functions
      # - Canonical lift/lower functions
      # - Interface method implementations
    end

    private def run_component(bytes : Bytes) : Int32
      # Create WASI Preview 2 context with builder pattern
      wasi = WASI::Preview2::Context.build
        .args(@wasm_args)
        .env(@env_vars.empty? ? {} of String => String : @env_vars)
        .inherit_stdio
        .build

      Log.debug { "WASI Preview 2 context created" }
      Log.debug { "  Args: #{@wasm_args.inspect}" } unless @wasm_args.empty?
      Log.debug { "  Env vars: #{@env_vars.size}" } unless @env_vars.empty?

      begin
        # Parse component
        component = Component::Binary::Parser.new(bytes).parse
        Log.debug { "Parsed component with #{component.core_modules.size} core module(s)" }

        # Extract and run the first core module
        # For simple components, this is just a wrapped core module
        if component.core_modules.empty?
          Log.error { "Component has no core modules to execute" }
          return 1
        end

        core_module_bytes = component.core_modules[0]
        Log.debug { "Extracted core module (#{core_module_bytes.size} bytes)" }

        # Parse the core module
        mod = Binary::Parser.parse(core_module_bytes, @input_file)
        Log.debug { "Parsed core module" }

        # Create a store and linker
        store = Runtime::Store.new
        linker = Runtime::Linker.new

        # Bind WASI Preview 2 interfaces to the module
        # For now, we'll use a hybrid approach:
        # - If the module has Preview 1 imports (wasi_snapshot_preview1), use Preview 1
        # - If it has Preview 2 imports, bind them to our Preview 2 interfaces

        has_preview1_imports = mod.imports.any? { |imp| imp.module_name == "wasi_snapshot_preview1" }

        if has_preview1_imports
          # Use Preview 1 bindings (backward compatibility)
          Log.debug { "Using WASI Preview 1 bindings for core module" }
          wasi_p1 = WASI::Context.new(@wasm_args, @env_vars, @preopen_dirs)
          setup_wasi_imports(linker, wasi_p1, store)
        else
          # Bind Preview 2 interfaces as host functions
          Log.debug { "Using WASI Preview 2 bindings for core module" }
          setup_preview2_imports(linker, store, wasi)
        end

        # Instantiate the module
        instance = linker.instantiate(store, mod)
        Log.debug { "Module instantiated" }

        # Find and call the entry point
        # Try _start first (WASI), then main, then run
        begin
          Log.debug { "Calling _start function" }
          instance.call("_start", [] of Runtime::Value)
        rescue
          begin
            Log.debug { "Calling main function" }
            instance.call("main", [] of Runtime::Value)
          rescue
            begin
              Log.debug { "Calling run function" }
              instance.call("run", [] of Runtime::Value)
            rescue ex
              Log.error { "No entry point found (_start, main, or run)" }
              return 1
            end
          end
        end

        return 0
      rescue ex : WASI::Preview1::CLI::ExitException
        # WASI exit was called (Preview 2 uses Preview 1's exception for now)
        return ex.code
      rescue ex : Exception
        Log.error { "Error executing component: #{ex.message}" }
        Log.debug { ex.backtrace.join("\n") }
        return 1
      end
    end

    # Setup WASI imports in the linker
    private def setup_wasi_imports(linker : Runtime::Linker, wasi : WASI::Context, store : Runtime::Store)
      # WASI Preview 1 functions (minimal stubs for now)
      # Full WASI implementation will be added in future updates

      # proc_exit: Exit the process (i32) -> ()
      linker.define_func_i32("wasi_snapshot_preview1", "proc_exit") do |code|
        raise WASI::CLI::ExitException.new(code)
      end

      # fd_write: Write to file descriptor (i32, i32, i32, i32) -> i32
      # Reads iovec structures from memory and writes to the specified file descriptor
      fd_write_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_write", fd_write_type) do |args|
        fd = args[0].as_i32
        iovs_ptr = args[1].as_i32
        iovs_len = args[2].as_i32
        nwritten_ptr = args[3].as_i32

        # Get memory from store
        memory = store.memory(0_u32)
        total_written = 0_u32

        # Read each iovec and write data
        iovs_len.times do |i|
          # Each iovec is 8 bytes: buf_ptr (4 bytes) + buf_len (4 bytes)
          iov_offset = iovs_ptr + (i * 8)

          # Read buf_ptr (u32 little-endian)
          buf_ptr_bytes = Bytes.new(4)
          memory.read(iov_offset.to_u32, buf_ptr_bytes)
          buf_ptr = IO::ByteFormat::LittleEndian.decode(UInt32, buf_ptr_bytes)

          # Read buf_len (u32 little-endian)
          buf_len_bytes = Bytes.new(4)
          memory.read((iov_offset + 4).to_u32, buf_len_bytes)
          buf_len = IO::ByteFormat::LittleEndian.decode(UInt32, buf_len_bytes)

          # Read the actual data
          data = Bytes.new(buf_len)
          memory.read(buf_ptr, data)

          # Write to appropriate file descriptor using WASI context
          bytes_written = case fd
                          when 1 # stdout
                            wasi.write_stdout(data)
                          when 2 # stderr
                            wasi.write_stderr(data)
                          else
                            0 # Unsupported fd
                          end

          total_written += bytes_written.to_u32
        end

        # Write total bytes written to nwritten_ptr
        nwritten_bytes = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(total_written, nwritten_bytes)
        memory.write(nwritten_ptr.to_u32, nwritten_bytes)

        [Runtime::Value.i32(0)] # Success (WASI errno 0)
      end

      # args_sizes_get: Get argument count and total size (i32, i32) -> i32
      args_sizes_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "args_sizes_get", args_sizes_type) do |args|
        argc_ptr = args[0].as_i32
        argv_buf_size_ptr = args[1].as_i32

        # Get memory from store
        memory = store.memory(0_u32)

        # Get arguments from WASI context
        arguments = wasi.get_arguments

        # Write argument count
        argc_bytes = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(arguments.size.to_u32, argc_bytes)
        memory.write(argc_ptr.to_u32, argc_bytes)

        # Calculate total buffer size needed (each arg + null terminator)
        total_size = arguments.sum { |arg| arg.bytesize + 1 }

        # Write buffer size
        buf_size_bytes = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(total_size.to_u32, buf_size_bytes)
        memory.write(argv_buf_size_ptr.to_u32, buf_size_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # args_get: Get arguments (i32, i32) -> i32
      args_get_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "args_get", args_get_type) do |args|
        argv_ptr = args[0].as_i32
        argv_buf_ptr = args[1].as_i32

        # Get memory from store
        memory = store.memory(0_u32)

        # Get arguments from WASI context
        arguments = wasi.get_arguments

        current_buf_offset = argv_buf_ptr.to_u32

        arguments.each_with_index do |arg, i|
          # Write pointer to string in argv array
          ptr_bytes = Bytes.new(4)
          IO::ByteFormat::LittleEndian.encode(current_buf_offset, ptr_bytes)
          memory.write((argv_ptr + i * 4).to_u32, ptr_bytes)

          # Write string data (with null terminator)
          arg_bytes = arg.to_slice
          memory.write(current_buf_offset, arg_bytes)
          memory.write(current_buf_offset + arg_bytes.size, Bytes[0]) # null terminator

          current_buf_offset += arg_bytes.size + 1
        end

        [Runtime::Value.i32(0)] # Success
      end

      # environ_sizes_get: Get environment variable count and total size (i32, i32) -> i32
      environ_sizes_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "environ_sizes_get", environ_sizes_type) do |args|
        environc_ptr = args[0].as_i32
        environ_buf_size_ptr = args[1].as_i32

        # Get memory from store
        memory = store.memory(0_u32)

        # Get environment variables from WASI context
        env_vars = wasi.get_environment

        # Write environment variable count
        environc_bytes = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(env_vars.size.to_u32, environc_bytes)
        memory.write(environc_ptr.to_u32, environc_bytes)

        # Calculate total buffer size needed (each var + null terminator)
        total_size = env_vars.sum { |var| var.bytesize + 1 }

        # Write buffer size
        buf_size_bytes = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(total_size.to_u32, buf_size_bytes)
        memory.write(environ_buf_size_ptr.to_u32, buf_size_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # environ_get: Get environment variables (i32, i32) -> i32
      environ_get_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "environ_get", environ_get_type) do |args|
        environ_ptr = args[0].as_i32
        environ_buf_ptr = args[1].as_i32

        # Get memory from store
        memory = store.memory(0_u32)

        # Get environment variables from WASI context
        env_vars = wasi.get_environment

        current_buf_offset = environ_buf_ptr.to_u32

        env_vars.each_with_index do |var, i|
          # Write pointer to string in environ array
          ptr_bytes = Bytes.new(4)
          IO::ByteFormat::LittleEndian.encode(current_buf_offset, ptr_bytes)
          memory.write((environ_ptr + i * 4).to_u32, ptr_bytes)

          # Write string data (with null terminator)
          var_bytes = var.to_slice
          memory.write(current_buf_offset, var_bytes)
          memory.write(current_buf_offset + var_bytes.size, Bytes[0]) # null terminator

          current_buf_offset += var_bytes.size + 1
        end

        [Runtime::Value.i32(0)] # Success
      end

      # clock_res_get: Get clock resolution (i32, i32) -> i32
      clock_res_get_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "clock_res_get", clock_res_get_type) do |args|
        clock_id = args[0].as_i32
        resolution_ptr = args[1].as_i32

        memory = store.memory(0_u32)

        # Resolution in nanoseconds
        # For all clocks, we use nanosecond resolution
        resolution = 1_u64 # 1 nanosecond

        # Write resolution (u64 little-endian)
        resolution_bytes = Bytes.new(8)
        IO::ByteFormat::LittleEndian.encode(resolution, resolution_bytes)
        memory.write(resolution_ptr.to_u32, resolution_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # clock_time_get: Get current time (i32, i64, i32) -> i32
      clock_time_get_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I64, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "clock_time_get", clock_time_get_type) do |args|
        clock_id = args[0].as_i32
        precision = args[1].as_i64
        time_ptr = args[2].as_i32

        memory = store.memory(0_u32)

        # Get current time in nanoseconds
        time_ns = case clock_id
                  when 0 # REALTIME
                    Time.utc.to_unix_ns.to_u64
                  when 1 # MONOTONIC
                    Awsm::WASI::Preview2::Interfaces::Clocks::MonotonicClock.now
                  else
                    Time.utc.to_unix_ns.to_u64
                  end

        # Write time (u64 little-endian)
        time_bytes = Bytes.new(8)
        IO::ByteFormat::LittleEndian.encode(time_ns, time_bytes)
        memory.write(time_ptr.to_u32, time_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # random_get: Get random bytes (i32, i32) -> i32
      random_get_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "random_get", random_get_type) do |args|
        buf_ptr = args[0].as_i32
        buf_len = args[1].as_i32

        memory = store.memory(0_u32)

        # Generate random bytes
        random_bytes = Random::Secure.random_bytes(buf_len)
        memory.write(buf_ptr.to_u32, random_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # sched_yield: Yield execution () -> i32
      linker.define_func_i32("wasi_snapshot_preview1", "sched_yield") do
        Fiber.yield
        0 # Success
      end

      # fd_close: Close file descriptor (i32) -> i32
      linker.define_func_i32_i32("wasi_snapshot_preview1", "fd_close") do |fd|
        result = wasi.close_fd(fd.to_u32)
        result.ok? ? 0 : result.unwrap_err.value.to_i32
      end

      # fd_read: Read from file descriptor (i32, i32, i32, i32) -> i32
      fd_read_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_read", fd_read_type) do |args|
        fd = args[0].as_i32
        iovs_ptr = args[1].as_i32
        iovs_len = args[2].as_i32
        nread_ptr = args[3].as_i32

        memory = store.memory(0_u32)
        total_read = 0_u32
        error_code = nil

        # Read each iovec
        iovs_len.times do |i|
          iov_offset = iovs_ptr + (i * 8)

          # Read buf_ptr
          buf_ptr_bytes = Bytes.new(4)
          memory.read(iov_offset.to_u32, buf_ptr_bytes)
          buf_ptr = IO::ByteFormat::LittleEndian.decode(UInt32, buf_ptr_bytes)

          # Read buf_len
          buf_len_bytes = Bytes.new(4)
          memory.read((iov_offset + 4).to_u32, buf_len_bytes)
          buf_len = IO::ByteFormat::LittleEndian.decode(UInt32, buf_len_bytes)

          # Read from file descriptor
          result = wasi.file_read(fd.to_u32, buf_len.to_u64)
          if result.err?
            error_code = result.unwrap_err.value.to_i32
            break
          end

          data = result.unwrap
          memory.write(buf_ptr, data)
          total_read += data.size.to_u32
        end

        # Return error if one occurred
        next [Runtime::Value.i32(error_code)] if error_code

        # Write total bytes read
        nread_bytes = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(total_read, nread_bytes)
        memory.write(nread_ptr.to_u32, nread_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # fd_pread: Read from file descriptor at offset (i32, i32, i32, i64, i32) -> i32
      # Like fd_read but with an explicit offset that doesn't change position
      fd_pread_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I64, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_pread", fd_pread_type) do |args|
        fd = args[0].as_i32.to_u32
        iovs_ptr = args[1].as_i32
        iovs_len = args[2].as_i32
        offset = args[3].as_i64.to_u64
        nread_ptr = args[4].as_i32

        memory = store.memory(0_u32)
        total_read = 0_u32
        error_code = nil
        current_offset = offset

        # Get file descriptor
        fd_obj = wasi.filesystem.get(fd)
        unless fd_obj
          nread_bytes = Bytes.new(4)
          IO::ByteFormat::LittleEndian.encode(0_u32, nread_bytes)
          memory.write(nread_ptr.to_u32, nread_bytes)
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        # Read each iovec
        iovs_len.times do |i|
          iov_offset = iovs_ptr + (i * 8)

          # Read buf_ptr
          buf_ptr_bytes = Bytes.new(4)
          memory.read(iov_offset.to_u32, buf_ptr_bytes)
          buf_ptr = IO::ByteFormat::LittleEndian.decode(UInt32, buf_ptr_bytes)

          # Read buf_len
          buf_len_bytes = Bytes.new(4)
          memory.read((iov_offset + 4).to_u32, buf_len_bytes)
          buf_len = IO::ByteFormat::LittleEndian.decode(UInt32, buf_len_bytes)

          # Read from file descriptor at position
          result = fd_obj.pread(buf_len.to_u64, current_offset)
          if result.err?
            error_code = result.unwrap_err.value.to_i32
            break
          end

          data = result.unwrap
          memory.write(buf_ptr, data)
          total_read += data.size.to_u32
          current_offset += data.size.to_u64
        end

        # Return error if one occurred
        next [Runtime::Value.i32(error_code)] if error_code

        # Write total bytes read
        nread_bytes = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(total_read, nread_bytes)
        memory.write(nread_ptr.to_u32, nread_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # fd_pwrite: Write to file descriptor at offset (i32, i32, i32, i64, i32) -> i32
      # Like fd_write but with an explicit offset that doesn't change position
      fd_pwrite_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I64, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_pwrite", fd_pwrite_type) do |args|
        fd = args[0].as_i32.to_u32
        iovs_ptr = args[1].as_i32
        iovs_len = args[2].as_i32
        offset = args[3].as_i64.to_u64
        nwritten_ptr = args[4].as_i32

        memory = store.memory(0_u32)
        total_written = 0_u32
        error_code = nil
        current_offset = offset

        # Get file descriptor
        fd_obj = wasi.filesystem.get(fd)
        unless fd_obj
          nwritten_bytes = Bytes.new(4)
          IO::ByteFormat::LittleEndian.encode(0_u32, nwritten_bytes)
          memory.write(nwritten_ptr.to_u32, nwritten_bytes)
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        # Write each iovec
        iovs_len.times do |i|
          iov_offset = iovs_ptr + (i * 8)

          # Read buf_ptr
          buf_ptr_bytes = Bytes.new(4)
          memory.read(iov_offset.to_u32, buf_ptr_bytes)
          buf_ptr = IO::ByteFormat::LittleEndian.decode(UInt32, buf_ptr_bytes)

          # Read buf_len
          buf_len_bytes = Bytes.new(4)
          memory.read((iov_offset + 4).to_u32, buf_len_bytes)
          buf_len = IO::ByteFormat::LittleEndian.decode(UInt32, buf_len_bytes)

          # Read data from memory
          data = Bytes.new(buf_len)
          memory.read(buf_ptr, data)

          # Write to file descriptor at position
          result = fd_obj.pwrite(data, current_offset)
          if result.err?
            error_code = result.unwrap_err.value.to_i32
            break
          end

          bytes_written = result.unwrap
          total_written += bytes_written.to_u32
          current_offset += bytes_written
        end

        # Return error if one occurred
        next [Runtime::Value.i32(error_code)] if error_code

        # Write total bytes written
        nwritten_bytes = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(total_written, nwritten_bytes)
        memory.write(nwritten_ptr.to_u32, nwritten_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # fd_seek: Reposition file offset (i32, i64, i32, i32) -> i32
      fd_seek_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I64, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_seek", fd_seek_type) do |args|
        fd = args[0].as_i32
        offset = args[1].as_i64
        whence_int = args[2].as_i32
        newoffset_ptr = args[3].as_i32

        memory = store.memory(0_u32)

        # Convert WASI whence to Crystal IO::Seek
        whence = case whence_int
                 when 0 then ::IO::Seek::Set
                 when 1 then ::IO::Seek::Current
                 when 2 then ::IO::Seek::End
                 else        ::IO::Seek::Set
                 end

        result = wasi.file_seek(fd.to_u32, offset, whence)
        next [Runtime::Value.i32(result.unwrap_err.value.to_i32)] if result.err?

        new_offset = result.unwrap

        # Write new offset (u64 little-endian)
        offset_bytes = Bytes.new(8)
        IO::ByteFormat::LittleEndian.encode(new_offset, offset_bytes)
        memory.write(newoffset_ptr.to_u32, offset_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # fd_tell: Get current file position (i32, i32) -> i32
      fd_tell_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_tell", fd_tell_type) do |args|
        fd = args[0].as_i32
        offset_ptr = args[1].as_i32

        memory = store.memory(0_u32)

        result = wasi.file_tell(fd.to_u32)
        next [Runtime::Value.i32(result.unwrap_err.value.to_i32)] if result.err?

        offset = result.unwrap

        # Write offset (u64 little-endian)
        offset_bytes = Bytes.new(8)
        IO::ByteFormat::LittleEndian.encode(offset, offset_bytes)
        memory.write(offset_ptr.to_u32, offset_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # fd_sync: Sync file data and metadata to storage (i32) -> i32
      linker.define_func_i32_i32("wasi_snapshot_preview1", "fd_sync") do |fd|
        fd_obj = wasi.filesystem.get(fd.to_u32)
        unless fd_obj
          next WASI::Errno::BadF.value.to_i32
        end
        result = fd_obj.sync
        result.ok? ? 0 : result.unwrap_err.value.to_i32
      end

      # fd_datasync: Sync file data to storage (i32) -> i32
      linker.define_func_i32_i32("wasi_snapshot_preview1", "fd_datasync") do |fd|
        fd_obj = wasi.filesystem.get(fd.to_u32)
        unless fd_obj
          next WASI::Errno::BadF.value.to_i32
        end
        result = fd_obj.datasync
        result.ok? ? 0 : result.unwrap_err.value.to_i32
      end

      # fd_filestat_get: Get file stats (i32, i32) -> i32
      fd_filestat_get_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_filestat_get", fd_filestat_get_type) do |args|
        fd = args[0].as_i32
        buf_ptr = args[1].as_i32

        memory = store.memory(0_u32)

        result = wasi.file_stat(fd.to_u32)
        next [Runtime::Value.i32(result.unwrap_err.value.to_i32)] if result.err?

        stat = result.unwrap

        # Write filestat structure (64 bytes in WASI)
        # dev (u64), ino (u64), filetype (u8), padding (7 bytes), nlink (u64), size (u64), atim (u64), mtim (u64), ctim (u64)
        offset = buf_ptr.to_u32

        # dev
        bytes = Bytes.new(8)
        IO::ByteFormat::LittleEndian.encode(stat.dev, bytes)
        memory.write(offset, bytes)
        offset += 8

        # ino
        IO::ByteFormat::LittleEndian.encode(stat.ino, bytes)
        memory.write(offset, bytes)
        offset += 8

        # filetype (u8) + 7 bytes padding
        memory.write(offset, Bytes[stat.file_type.value, 0, 0, 0, 0, 0, 0, 0])
        offset += 8

        # nlink
        IO::ByteFormat::LittleEndian.encode(stat.nlink, bytes)
        memory.write(offset, bytes)
        offset += 8

        # size
        IO::ByteFormat::LittleEndian.encode(stat.size, bytes)
        memory.write(offset, bytes)
        offset += 8

        # atim
        IO::ByteFormat::LittleEndian.encode(stat.atim, bytes)
        memory.write(offset, bytes)
        offset += 8

        # mtim
        IO::ByteFormat::LittleEndian.encode(stat.mtim, bytes)
        memory.write(offset, bytes)
        offset += 8

        # ctim
        IO::ByteFormat::LittleEndian.encode(stat.ctim, bytes)
        memory.write(offset, bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # fd_filestat_set_size: Set file size (i32, i64) -> i32
      fd_filestat_set_size_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I64],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_filestat_set_size", fd_filestat_set_size_type) do |args|
        fd = args[0].as_i32.to_u32
        size = args[1].as_i64.to_u64

        fd_obj = wasi.filesystem.get(fd)
        unless fd_obj
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        unless fd_obj.io
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        # Crystal doesn't have direct truncate API
        # We need to use File.open with truncate mode for size=0
        # For arbitrary sizes, we'd need platform-specific calls
        begin
          if size == 0
            # Truncate to zero by opening with truncate
            File.open(fd_obj.path, "w") { }
            [Runtime::Value.i32(0)]
          else
            # For non-zero sizes, return ENOSYS as we can't easily implement this
            # A proper implementation would use ftruncate system call
            [Runtime::Value.i32(WASI::Errno::NoSys.value.to_i32)]
          end
        rescue
          [Runtime::Value.i32(WASI::Errno::Io.value.to_i32)]
        end
      end

      # fd_filestat_set_times: Set file times (i32, i64, i64, i32) -> i32
      fd_filestat_set_times_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I64, Types::ValueType::I64, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_filestat_set_times", fd_filestat_set_times_type) do |args|
        fd = args[0].as_i32.to_u32
        atim = args[1].as_i64.to_u64
        mtim = args[2].as_i64.to_u64
        fst_flags = args[3].as_i32.to_u16

        fd_obj = wasi.filesystem.get(fd)
        unless fd_obj
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        # Crystal doesn't have a direct way to set file times
        # For now, return success without actually setting times
        # A proper implementation would use system calls
        [Runtime::Value.i32(0)]
      end

      # fd_fdstat_get: Get file descriptor stats (i32, i32) -> i32
      fd_fdstat_get_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_fdstat_get", fd_fdstat_get_type) do |args|
        fd = args[0].as_i32
        buf_ptr = args[1].as_i32

        memory = store.memory(0_u32)

        # Get file descriptor from filesystem table
        fd_obj = wasi.filesystem.get(fd.to_u32)
        unless fd_obj
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        # Write fdstat structure (24 bytes)
        offset = buf_ptr.to_u32

        # fs_filetype (u8)
        memory.write(offset, Bytes[fd_obj.descriptor_type.value])
        offset += 1

        # fs_flags (u16) - little endian
        flags_bytes = Bytes.new(2)
        IO::ByteFormat::LittleEndian.encode(fd_obj.flags.value.to_u16, flags_bytes)
        memory.write(offset, flags_bytes)
        offset += 2

        # padding (5 bytes)
        memory.write(offset, Bytes[0, 0, 0, 0, 0])
        offset += 5

        # fs_rights_base (u64) - all rights for now
        rights_bytes = Bytes.new(8)
        IO::ByteFormat::LittleEndian.encode(UInt64::MAX, rights_bytes)
        memory.write(offset, rights_bytes)
        offset += 8

        # fs_rights_inheriting (u64)
        IO::ByteFormat::LittleEndian.encode(UInt64::MAX, rights_bytes)
        memory.write(offset, rights_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # fd_fdstat_set_flags: Set file descriptor flags (i32, i32) -> i32
      fd_fdstat_set_flags_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_fdstat_set_flags", fd_fdstat_set_flags_type) do |args|
        fd = args[0].as_i32.to_u32
        flags = args[1].as_i32.to_u16

        fd_obj = wasi.filesystem.get(fd)
        unless fd_obj
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        # Setting flags is complex and often not fully supported
        # Return success for now as a best-effort stub
        [Runtime::Value.i32(0)]
      end

      # fd_fdstat_set_rights: Set file descriptor rights (i32, i64, i64) -> i32
      fd_fdstat_set_rights_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I64, Types::ValueType::I64],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_fdstat_set_rights", fd_fdstat_set_rights_type) do |args|
        fd = args[0].as_i32.to_u32
        rights_base = args[1].as_i64.to_u64
        rights_inheriting = args[2].as_i64.to_u64

        fd_obj = wasi.filesystem.get(fd)
        unless fd_obj
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        # Rights management is not implemented - return success as best-effort stub
        [Runtime::Value.i32(0)]
      end

      # fd_renumber: Renumber a file descriptor (i32, i32) -> i32
      fd_renumber_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_renumber", fd_renumber_type) do |args|
        from_fd = args[0].as_i32.to_u32
        to_fd = args[1].as_i32.to_u32

        # Renumbering file descriptors is complex with our current architecture
        # Return ENOSYS for now
        [Runtime::Value.i32(WASI::Errno::NoSys.value.to_i32)]
      end

      # fd_allocate: Preallocate space in a file (i32, i64, i64) -> i32
      fd_allocate_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I64, Types::ValueType::I64],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_allocate", fd_allocate_type) do |args|
        fd = args[0].as_i32.to_u32
        offset = args[1].as_i64.to_u64
        len = args[2].as_i64.to_u64

        fd_obj = wasi.filesystem.get(fd)
        unless fd_obj
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        # fd_allocate (posix_fallocate) is not available in Crystal
        # Return success - the space will be allocated on write
        [Runtime::Value.i32(0)]
      end

      # fd_advise: Provide file advisory information (i32, i64, i64, i32) -> i32
      fd_advise_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I64, Types::ValueType::I64, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_advise", fd_advise_type) do |args|
        fd = args[0].as_i32.to_u32
        offset = args[1].as_i64.to_u64
        len = args[2].as_i64.to_u64
        advice = args[3].as_i32

        fd_obj = wasi.filesystem.get(fd)
        unless fd_obj
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        # fd_advise (posix_fadvise) is advisory only - return success
        [Runtime::Value.i32(0)]
      end

      # fd_readdir: Read directory entries (i32, i32, i32, i64, i32) -> i32
      # Params:
      #   fd: directory file descriptor
      #   buf: pointer to buffer for dirent entries
      #   buf_len: size of buffer in bytes
      #   cookie: offset to start reading from (use 0 for start, or d_next from previous call)
      #   bufused_ptr: pointer to write number of bytes used
      # Returns: errno
      #
      # Dirent structure (variable length):
      #   d_next: u64 (8 bytes) - offset of next entry
      #   d_ino: u64 (8 bytes) - inode number (always 0 for us)
      #   d_namlen: u32 (4 bytes) - length of name
      #   d_type: u8 (1 byte) - file type
      #   d_name: variable - file name (NOT null terminated)
      fd_readdir_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I64, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_readdir", fd_readdir_type) do |args|
        fd = args[0].as_i32.to_u32
        buf_ptr = args[1].as_i32.to_u32
        buf_len = args[2].as_i32.to_u32
        cookie = args[3].as_i64.to_u64
        bufused_ptr = args[4].as_i32.to_u32

        memory = store.memory(0_u32)

        # Get file descriptor and verify it's a directory
        fd_obj = wasi.filesystem.get(fd)
        unless fd_obj
          # Write 0 to bufused
          bufused_bytes = Bytes.new(4)
          IO::ByteFormat::LittleEndian.encode(0_u32, bufused_bytes)
          memory.write(bufused_ptr, bufused_bytes)
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        unless fd_obj.descriptor_type.directory?
          bufused_bytes = Bytes.new(4)
          IO::ByteFormat::LittleEndian.encode(0_u32, bufused_bytes)
          memory.write(bufused_ptr, bufused_bytes)
          next [Runtime::Value.i32(WASI::Errno::NotDir.value.to_i32)]
        end

        # Read directory entries
        result = fd_obj.read_dir
        unless result.ok?
          bufused_bytes = Bytes.new(4)
          IO::ByteFormat::LittleEndian.encode(0_u32, bufused_bytes)
          memory.write(bufused_ptr, bufused_bytes)
          next [Runtime::Value.i32(result.unwrap_err.value.to_i32)]
        end

        entries = result.unwrap

        # Write entries to buffer, starting from cookie position
        bytes_written = 0_u32
        current_offset = buf_ptr
        entry_index = cookie.to_i32 # cookie represents entry index

        while entry_index < entries.size && bytes_written < buf_len
          entry = entries[entry_index]
          name_bytes = entry.name.to_slice

          # Dirent size: 8 (d_next) + 8 (d_ino) + 4 (d_namlen) + 1 (d_type) + name_len = 21 + name_len
          # But we need padding for alignment - the fixed part is 24 bytes (8+8+4+1+3 padding before name)
          dirent_size = 24_u32 + name_bytes.size.to_u32

          # Check if this entry fits in remaining buffer
          break if bytes_written + dirent_size > buf_len

          # Write d_next (u64) - index of next entry
          next_entry_bytes = Bytes.new(8)
          IO::ByteFormat::LittleEndian.encode((entry_index + 1).to_u64, next_entry_bytes)
          memory.write(current_offset, next_entry_bytes)

          # Write d_ino (u64) - inode (we use 0)
          ino_bytes = Bytes.new(8)
          IO::ByteFormat::LittleEndian.encode(0_u64, ino_bytes)
          memory.write(current_offset + 8, ino_bytes)

          # Write d_namlen (u32)
          namlen_bytes = Bytes.new(4)
          IO::ByteFormat::LittleEndian.encode(name_bytes.size.to_u32, namlen_bytes)
          memory.write(current_offset + 16, namlen_bytes)

          # Write d_type (u8)
          d_type = entry.file_type.value
          memory.write(current_offset + 20, Bytes[d_type])

          # Padding (3 bytes to align to 24)
          memory.write(current_offset + 21, Bytes[0, 0, 0])

          # Write d_name (name_len bytes, not null terminated)
          memory.write(current_offset + 24, name_bytes)

          bytes_written += dirent_size
          current_offset += dirent_size
          entry_index += 1
        end

        # Write bufused
        bufused_bytes = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(bytes_written, bufused_bytes)
        memory.write(bufused_ptr, bufused_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # fd_prestat_get: Get preopen info (i32, i32) -> i32
      fd_prestat_get_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_prestat_get", fd_prestat_get_type) do |args|
        fd = args[0].as_i32
        buf_ptr = args[1].as_i32

        memory = store.memory(0_u32)

        # Find matching preopen
        preopen = wasi.preopens.find { |p| p.descriptor == fd.to_u32 }
        unless preopen
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        # Write prestat structure (8 bytes)
        # tag (u8): 0 for dir
        memory.write(buf_ptr.to_u32, Bytes[0, 0, 0, 0]) # tag + padding

        # pr_name_len (u32)
        len_bytes = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(preopen.path.bytesize.to_u32, len_bytes)
        memory.write(buf_ptr.to_u32 + 4, len_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # fd_prestat_dir_name: Get preopen directory name (i32, i32, i32) -> i32
      fd_prestat_dir_name_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "fd_prestat_dir_name", fd_prestat_dir_name_type) do |args|
        fd = args[0].as_i32
        path_ptr = args[1].as_i32
        path_len = args[2].as_i32

        memory = store.memory(0_u32)

        # Find matching preopen
        preopen = wasi.preopens.find { |p| p.descriptor == fd.to_u32 }
        unless preopen
          next [Runtime::Value.i32(WASI::Errno::BadF.value.to_i32)]
        end

        # Write path (no null terminator for WASI)
        path_bytes = preopen.path.to_slice
        max_len = [path_bytes.size, path_len].min
        memory.write(path_ptr.to_u32, path_bytes[0, max_len])

        [Runtime::Value.i32(0)] # Success
      end

      # path_open: Open file by path - simplified version (i32, i32, i32, i32, i32, i64, i64, i32, i32) -> i32
      path_open_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32,
                 Types::ValueType::I32, Types::ValueType::I64, Types::ValueType::I64, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "path_open", path_open_type) do |args|
        dirfd = args[0].as_i32
        dirflags = args[1].as_i32
        path_ptr = args[2].as_i32
        path_len = args[3].as_i32
        oflags = args[4].as_i32
        fs_rights_base = args[5].as_i64
        fs_rights_inheriting = args[6].as_i64
        fdflags = args[7].as_i32
        fd_ptr = args[8].as_i32

        memory = store.memory(0_u32)

        # Read path
        path_bytes = Bytes.new(path_len)
        memory.read(path_ptr.to_u32, path_bytes)
        path = String.new(path_bytes)

        # Convert WASI oflags to OpenFlags
        open_flags = WASI::Filesystem::OpenFlags::None
        open_flags |= WASI::Filesystem::OpenFlags::Create if (oflags & 0x01) != 0
        open_flags |= WASI::Filesystem::OpenFlags::Directory if (oflags & 0x02) != 0
        open_flags |= WASI::Filesystem::OpenFlags::Exclusive if (oflags & 0x04) != 0
        open_flags |= WASI::Filesystem::OpenFlags::Truncate if (oflags & 0x08) != 0

        result = wasi.open_file(path, open_flags)
        next [Runtime::Value.i32(result.unwrap_err.value.to_i32)] if result.err?

        fd = result.unwrap

        # Write fd
        fd_bytes = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(fd, fd_bytes)
        memory.write(fd_ptr.to_u32, fd_bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # path_filestat_get: Get file stats by path (i32, i32, i32, i32, i32) -> i32
      path_filestat_get_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "path_filestat_get", path_filestat_get_type) do |args|
        dirfd = args[0].as_i32
        flags = args[1].as_i32
        path_ptr = args[2].as_i32
        path_len = args[3].as_i32
        buf_ptr = args[4].as_i32

        memory = store.memory(0_u32)

        # Read path
        path_bytes = Bytes.new(path_len)
        memory.read(path_ptr.to_u32, path_bytes)
        path = String.new(path_bytes)

        result = wasi.path_filestat_get(path)
        next [Runtime::Value.i32(result.unwrap_err.value.to_i32)] if result.err?

        stat = result.unwrap

        # Write filestat (same as fd_filestat_get)
        offset = buf_ptr.to_u32
        bytes = Bytes.new(8)

        IO::ByteFormat::LittleEndian.encode(stat.dev, bytes)
        memory.write(offset, bytes)
        offset += 8

        IO::ByteFormat::LittleEndian.encode(stat.ino, bytes)
        memory.write(offset, bytes)
        offset += 8

        memory.write(offset, Bytes[stat.file_type.value, 0, 0, 0, 0, 0, 0, 0])
        offset += 8

        IO::ByteFormat::LittleEndian.encode(stat.nlink, bytes)
        memory.write(offset, bytes)
        offset += 8

        IO::ByteFormat::LittleEndian.encode(stat.size, bytes)
        memory.write(offset, bytes)
        offset += 8

        IO::ByteFormat::LittleEndian.encode(stat.atim, bytes)
        memory.write(offset, bytes)
        offset += 8

        IO::ByteFormat::LittleEndian.encode(stat.mtim, bytes)
        memory.write(offset, bytes)
        offset += 8

        IO::ByteFormat::LittleEndian.encode(stat.ctim, bytes)
        memory.write(offset, bytes)

        [Runtime::Value.i32(0)] # Success
      end

      # path_create_directory: Create directory (i32, i32, i32) -> i32
      path_create_directory_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "path_create_directory", path_create_directory_type) do |args|
        dirfd = args[0].as_i32
        path_ptr = args[1].as_i32
        path_len = args[2].as_i32

        memory = store.memory(0_u32)

        # Read path
        path_bytes = Bytes.new(path_len)
        memory.read(path_ptr.to_u32, path_bytes)
        path = String.new(path_bytes)

        result = wasi.path_create_directory(path)
        result.ok? ? [Runtime::Value.i32(0)] : [Runtime::Value.i32(result.unwrap_err.value.to_i32)]
      end

      # path_remove_directory: Remove directory (i32, i32, i32) -> i32
      path_remove_directory_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "path_remove_directory", path_remove_directory_type) do |args|
        dirfd = args[0].as_i32
        path_ptr = args[1].as_i32
        path_len = args[2].as_i32

        memory = store.memory(0_u32)

        # Read path
        path_bytes = Bytes.new(path_len)
        memory.read(path_ptr.to_u32, path_bytes)
        path = String.new(path_bytes)

        result = wasi.path_remove_directory(path)
        result.ok? ? [Runtime::Value.i32(0)] : [Runtime::Value.i32(result.unwrap_err.value.to_i32)]
      end

      # path_unlink_file: Delete file (i32, i32, i32) -> i32
      path_unlink_file_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "path_unlink_file", path_unlink_file_type) do |args|
        dirfd = args[0].as_i32
        path_ptr = args[1].as_i32
        path_len = args[2].as_i32

        memory = store.memory(0_u32)

        # Read path
        path_bytes = Bytes.new(path_len)
        memory.read(path_ptr.to_u32, path_bytes)
        path = String.new(path_bytes)

        result = wasi.path_unlink_file(path)
        result.ok? ? [Runtime::Value.i32(0)] : [Runtime::Value.i32(result.unwrap_err.value.to_i32)]
      end

      # path_rename: Rename file or directory (i32, i32, i32, i32, i32, i32) -> i32
      path_rename_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32,
                 Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "path_rename", path_rename_type) do |args|
        old_dirfd = args[0].as_i32
        old_path_ptr = args[1].as_i32
        old_path_len = args[2].as_i32
        new_dirfd = args[3].as_i32
        new_path_ptr = args[4].as_i32
        new_path_len = args[5].as_i32

        memory = store.memory(0_u32)

        # Read old path
        old_path_bytes = Bytes.new(old_path_len)
        memory.read(old_path_ptr.to_u32, old_path_bytes)
        old_path = String.new(old_path_bytes)

        # Read new path
        new_path_bytes = Bytes.new(new_path_len)
        memory.read(new_path_ptr.to_u32, new_path_bytes)
        new_path = String.new(new_path_bytes)

        result = wasi.path_rename(old_path, new_path)
        result.ok? ? [Runtime::Value.i32(0)] : [Runtime::Value.i32(result.unwrap_err.value.to_i32)]
      end

      # sock_accept: Accept a connection (i32, i32, i32, i32) -> i32
      # Note: Socket support in Preview 1 requires file descriptor refactoring.
      # Use Preview 2 wasi:sockets interfaces for full socket support.
      sock_accept_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "sock_accept", sock_accept_type) do |args|
        # Return ENOSYS (52) - function not supported
        # Full socket support available via WASI Preview 2 interfaces
        [Runtime::Value.i32(52)]
      end

      # sock_recv: Receive from socket (i32, i32, i32, i32, i32, i32) -> i32
      sock_recv_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "sock_recv", sock_recv_type) do |args|
        # Return ENOSYS (52) - function not supported
        [Runtime::Value.i32(52)]
      end

      # sock_send: Send to socket (i32, i32, i32, i32, i32) -> i32
      sock_send_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "sock_send", sock_send_type) do |args|
        # Return ENOSYS (52) - function not supported
        [Runtime::Value.i32(52)]
      end

      # sock_shutdown: Shutdown socket (i32, i32) -> i32
      sock_shutdown_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "sock_shutdown", sock_shutdown_type) do |args|
        # Return ENOSYS (52) - function not supported
        [Runtime::Value.i32(52)]
      end

      # poll_oneoff: Poll for events on subscriptions (i32, i32, i32, i32) -> i32
      # Params:
      #   in_ptr: pointer to array of subscriptions
      #   out_ptr: pointer to array of events (output)
      #   nsubscriptions: number of subscriptions
      #   nevents_ptr: pointer to write number of triggered events
      # Returns: errno
      #
      # Subscription structure (48 bytes):
      #   userdata: u64       @ 0
      #   u.tag: u8           @ 8  (0=clock, 1=fd_read, 2=fd_write)
      #   u.u.clock:
      #     id: u32           @ 16
      #     timeout: u64      @ 24
      #     precision: u64    @ 32
      #     flags: u16        @ 40 (bit 0: absolute time if set)
      #   u.u.fd_readwrite:
      #     file_descriptor: u32 @ 16
      #
      # Event structure (32 bytes):
      #   userdata: u64       @ 0
      #   error: u16          @ 8
      #   type: u8            @ 10
      #   fd_readwrite:
      #     nbytes: u64       @ 16
      #     flags: u16        @ 24
      poll_oneoff_type = Types::FuncType.new(
        params: [Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32, Types::ValueType::I32],
        results: [Types::ValueType::I32]
      )
      linker.define_function("wasi_snapshot_preview1", "poll_oneoff", poll_oneoff_type) do |args|
        in_ptr = args[0].as_i32.to_u32
        out_ptr = args[1].as_i32.to_u32
        nsubscriptions = args[2].as_i32.to_u32
        nevents_ptr = args[3].as_i32.to_u32

        memory = store.memory(0_u32)

        # No subscriptions is an error
        if nsubscriptions == 0
          [Runtime::Value.i32(28)] # EINVAL
        else
          # Track events that have triggered
          events = [] of {userdata: UInt64, error: UInt16, event_type: UInt8, nbytes: UInt64, flags: UInt16}

          # Find the earliest clock deadline to sleep until
          earliest_deadline : Time? = nil
          now = Time.utc

          # First pass: process all subscriptions
          nsubscriptions.times do |i|
            sub_offset = in_ptr + (i * 48)

            # Read userdata (u64 @ offset 0)
            userdata_bytes = Bytes.new(8)
            memory.read(sub_offset, userdata_bytes)
            userdata = IO::ByteFormat::LittleEndian.decode(UInt64, userdata_bytes)

            # Read subscription tag (u8 @ offset 8)
            tag_bytes = Bytes.new(1)
            memory.read(sub_offset + 8, tag_bytes)
            tag = tag_bytes[0]

            case tag
            when 0 # Clock subscription
              # Read clock id (u32 @ offset 16)
              clock_id_bytes = Bytes.new(4)
              memory.read(sub_offset + 16, clock_id_bytes)
              clock_id = IO::ByteFormat::LittleEndian.decode(UInt32, clock_id_bytes)

              # Read timeout (u64 @ offset 24)
              timeout_bytes = Bytes.new(8)
              memory.read(sub_offset + 24, timeout_bytes)
              timeout_ns = IO::ByteFormat::LittleEndian.decode(UInt64, timeout_bytes)

              # Read flags (u16 @ offset 40)
              flags_bytes = Bytes.new(2)
              memory.read(sub_offset + 40, flags_bytes)
              flags = IO::ByteFormat::LittleEndian.decode(UInt16, flags_bytes)

              # Calculate deadline
              is_absolute = (flags & 1) != 0
              deadline = if is_absolute
                           # Absolute time - timeout_ns is nanoseconds since Unix epoch
                           Time.unix_ns(timeout_ns.to_i64)
                         else
                           # Relative time - timeout_ns is nanoseconds from now
                           now + timeout_ns.nanoseconds
                         end

              # Track earliest deadline
              if earliest_deadline.nil? || deadline < earliest_deadline.not_nil!
                earliest_deadline = deadline
              end

              # Check if deadline already passed
              if deadline <= now
                events << {userdata: userdata, error: 0_u16, event_type: 0_u8, nbytes: 0_u64, flags: 0_u16}
              end
            when 1 # FD read subscription
              # Read file_descriptor (u32 @ offset 16)
              fd_bytes = Bytes.new(4)
              memory.read(sub_offset + 16, fd_bytes)
              fd = IO::ByteFormat::LittleEndian.decode(UInt32, fd_bytes)

              # Check if FD is valid
              fd_handle = wasi.filesystem.get(fd)
              if fd_handle.nil? && fd > 2                                                                   # 0, 1, 2 are stdio
                events << {userdata: userdata, error: 8_u16, event_type: 1_u8, nbytes: 0_u64, flags: 0_u16} # EBADF
              else
                # For now, report FD as ready immediately (non-blocking stub)
                # A proper implementation would use IO::Select or similar
                events << {userdata: userdata, error: 0_u16, event_type: 1_u8, nbytes: 0_u64, flags: 0_u16}
              end
            when 2 # FD write subscription
              # Read file_descriptor (u32 @ offset 16)
              fd_bytes = Bytes.new(4)
              memory.read(sub_offset + 16, fd_bytes)
              fd = IO::ByteFormat::LittleEndian.decode(UInt32, fd_bytes)

              # Check if FD is valid
              fd_handle = wasi.filesystem.get(fd)
              if fd_handle.nil? && fd > 2                                                                   # 0, 1, 2 are stdio
                events << {userdata: userdata, error: 8_u16, event_type: 2_u8, nbytes: 0_u64, flags: 0_u16} # EBADF
              else
                # For now, report FD as ready immediately (non-blocking stub)
                events << {userdata: userdata, error: 0_u16, event_type: 2_u8, nbytes: 0_u64, flags: 0_u16}
              end
            else
              # Unknown subscription type - return error
              events << {userdata: userdata, error: 28_u16, event_type: tag, nbytes: 0_u64, flags: 0_u16} # EINVAL
            end
          end

          # If no events yet and we have a clock deadline, sleep until it
          if events.empty? && earliest_deadline
            sleep_duration = earliest_deadline.not_nil! - Time.utc
            if sleep_duration.total_nanoseconds > 0
              sleep(sleep_duration)
            end

            # After sleeping, process clock subscriptions again to generate events
            nsubscriptions.times do |i|
              sub_offset = in_ptr + (i * 48)

              # Read tag
              tag_bytes = Bytes.new(1)
              memory.read(sub_offset + 8, tag_bytes)
              tag = tag_bytes[0]

              next unless tag == 0 # Only clock subscriptions

              # Read userdata
              userdata_bytes = Bytes.new(8)
              memory.read(sub_offset, userdata_bytes)
              userdata = IO::ByteFormat::LittleEndian.decode(UInt64, userdata_bytes)

              # Read timeout and flags
              timeout_bytes = Bytes.new(8)
              memory.read(sub_offset + 24, timeout_bytes)
              timeout_ns = IO::ByteFormat::LittleEndian.decode(UInt64, timeout_bytes)

              flags_bytes = Bytes.new(2)
              memory.read(sub_offset + 40, flags_bytes)
              flags = IO::ByteFormat::LittleEndian.decode(UInt16, flags_bytes)

              is_absolute = (flags & 1) != 0
              now = Time.utc
              deadline = if is_absolute
                           Time.unix_ns(timeout_ns.to_i64)
                         else
                           # For relative, we slept the full duration so it's ready
                           now
                         end

              if deadline <= now
                events << {userdata: userdata, error: 0_u16, event_type: 0_u8, nbytes: 0_u64, flags: 0_u16}
              end
            end
          end

          # Write events to output buffer
          events.each_with_index do |event, i|
            event_offset = out_ptr + (i * 32)

            # Write userdata (u64 @ offset 0)
            userdata_bytes = Bytes.new(8)
            IO::ByteFormat::LittleEndian.encode(event[:userdata], userdata_bytes)
            memory.write(event_offset, userdata_bytes)

            # Write error (u16 @ offset 8)
            error_bytes = Bytes.new(2)
            IO::ByteFormat::LittleEndian.encode(event[:error], error_bytes)
            memory.write(event_offset + 8, error_bytes)

            # Write type (u8 @ offset 10)
            memory.write(event_offset + 10, Bytes[event[:event_type]])

            # Write fd_readwrite.nbytes (u64 @ offset 16)
            nbytes_bytes = Bytes.new(8)
            IO::ByteFormat::LittleEndian.encode(event[:nbytes], nbytes_bytes)
            memory.write(event_offset + 16, nbytes_bytes)

            # Write fd_readwrite.flags (u16 @ offset 24)
            flags_bytes = Bytes.new(2)
            IO::ByteFormat::LittleEndian.encode(event[:flags], flags_bytes)
            memory.write(event_offset + 24, flags_bytes)
          end

          # Write number of events
          nevents_bytes = Bytes.new(4)
          IO::ByteFormat::LittleEndian.encode(events.size.to_u32, nevents_bytes)
          memory.write(nevents_ptr, nevents_bytes)

          [Runtime::Value.i32(0)] # Success
        end
      end
    end
  end
end
