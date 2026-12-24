# awsm-cli

> [!WARNING]
> **Experimental.** WASI Preview 1 is incomplete and is **not a security sandbox** yet. WASI 0.2 and 0.3 cannot be used by a guest yet. **Do not run untrusted WebAssembly with it.**

[![CI](https://github.com/awsm-cr/awsm-cli/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-cli/actions/workflows/ci.yml)

Standalone command-line interface and toolchain for running, assembling, disassembling, inspecting, and validating WebAssembly modules and components with [`awsm`](https://github.com/awsm-cr/awsm).

## Installation & Build

```bash
git clone https://github.com/awsm-cr/awsm-cli.git
cd awsm-cli
shards install
shards build --release --no-debug
./bin/awsm --version
```

For faster development builds:

```bash
crystal build src/cli_main.cr -o bin/awsm
```

## Usage

### Running WebAssembly Programs

```bash
# Run a WASM module (auto-detects core module or component)
awsm run -i program.wasm

# Pass arguments to the program
awsm run -i program.wasm arg1 arg2 arg3

# Set environment variables
awsm run -i program.wasm --env DEBUG=1 --env PATH=/usr/bin

# Preopen directories for filesystem access
awsm run -i program.wasm --dir /tmp --dir /app/data

# Verbose output for debugging
awsm run -i program.wasm -v
```

### Converting Between Binary and Text Formats

```bash
# Disassemble: Convert WASM binary to WAT text format
awsm disassemble -i module.wasm -o module.wat

# Assemble: Convert WAT text to WASM binary
awsm assemble -i module.wat -o module.wasm
```

### Validating and Inspecting Modules

```bash
# Parse and re-encode a module (validates round-trip)
awsm compile -i module.wasm -o module_copy.wasm

# Inspect a component's structure
awsm inspect -i component.wasm

# Validate a component
awsm validate -i component.wasm
```

### Working with Components

```bash
# Wrap a core WASM module in a component
awsm component-new -i module.wasm -o component.wasm

# Parse a component binary
awsm parse-component -i component.wasm

# Parse a WIT (WebAssembly Interface Types) file
awsm parse-wit -i interface.wit -o formatted.wit
```

### Controlling Log Output

`awsm` uses Crystal's `Log` framework (routed via `Logit`). Control output verbosity:

```bash
# Show only errors
LOG_LEVEL=ERROR awsm run -i program.wasm

# Show info and errors (default)
LOG_LEVEL=INFO awsm run -i program.wasm

# Show debug output (equivalent to -v flag)
LOG_LEVEL=DEBUG awsm run -i program.wasm
```

## License

MIT — see [LICENSE](LICENSE).
