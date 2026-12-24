# awsm-cli

> [!WARNING]
> **Experimental.** WASI Preview 1 is incomplete and is **not a security sandbox** yet. WASI 0.2 and 0.3 cannot be used by a guest yet. **Do not run untrusted WebAssembly with it.**

[![CI](https://github.com/awsm-cr/awsm-cli/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-cli/actions/workflows/ci.yml)

The `awsm` command: run, check and convert WebAssembly modules with the [`awsm`](https://github.com/awsm-cr/awsm) runtime.

## Installation

```bash
git clone https://github.com/awsm-cr/awsm-cli.git
cd awsm-cli
shards install
shards build --release --no-debug
./bin/awsm --version
```

## Running programs

```bash
# Options come before the file; everything after it goes to the program.
awsm run program.wasm --its-own-option input.txt

# A program sees no files, environment or network unless you say so.
awsm run --dir . program.wasm                      # the current directory, as .
awsm run --dir ./data::/data program.wasm          # ./data, as /data
awsm run --read-only-dir ./data::/data program.wasm
awsm run --env DEBUG=1 --env HOME program.wasm     # HOME takes the host's value
awsm run --tcp-listen 127.0.0.1:8080 program.wasm  # an already listening socket

# Call one export and print what it returns.
awsm run --invoke factorial factorial.wasm 5

# Stop after a number of instructions.
awsm run --fuel 1000000 program.wasm
```

`run` calls `_start`, or `main` if there is none. It accepts text (`.wat`) modules too. Running components is not supported yet.

Exit codes follow wasmtime: the program's own, 134 if it trapped, 1 for other errors and 2 for wrong usage.

## Other commands

```bash
awsm validate module.wasm            # a core module or a component
awsm inspect module.wasm             # imports, exports and contents
awsm assemble module.wat             # writes module.wasm
awsm disassemble module.wasm -o -    # -o FILE, or - for stdout
awsm compile module.wasm             # validates and re-encodes
awsm component-new module.wasm       # wraps a module in a component
awsm parse-component component.wasm  # counts sections
awsm parse-wit interface.wit         # checks and formats WIT
```

`awsm COMMAND --help` lists a command's options.

## Logging

Logs go to stderr: `-v` shows warnings, `-vv` info, `-vvv` debug and `-vvvv` trace messages. `--log-file FILE` writes everything as JSON, and `--otlp URL` or `OTLP_ENDPOINT` sends it to an OpenTelemetry collector.

## Conformance

`conformance/wasi/run.py` runs the prebuilt programs of the official [wasi-testsuite](https://github.com/WebAssembly/wasi-testsuite) and fails unless exactly the tests in `known_failures.txt` fail:

```bash
python3 conformance/wasi/run.py bin/awsm
```

`conformance/programs/run.py` compiles the C and Rust programs beside it and fails unless awsm and wasmtime agree on their output, exit code and the files they leave behind:

```bash
python3 conformance/programs/run.py bin/awsm
```

## License

MIT — see [LICENSE](LICENSE).
