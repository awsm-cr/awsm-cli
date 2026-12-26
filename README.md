# awsm-cli

> [!NOTE]
> The sandbox has not had an independent audit. [SECURITY.md](https://github.com/awsm-cr/awsm/blob/main/SECURITY.md) says how to run programs you do not trust.

[![CI](https://github.com/awsm-cr/awsm-cli/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-cli/actions/workflows/ci.yml)

The `awsm` command: run, serve, check and convert WebAssembly modules and components with the [`awsm`](https://github.com/awsm-cr/awsm) runtime.

## Installation

```bash
git clone --branch v0.1.0 https://github.com/awsm-cr/awsm-cli.git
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

# Stop after a number of instructions, or of seconds.
awsm run --fuel 1000000 program.wasm
awsm run --timeout 2.5 program.wasm

# Allow 64 MiB for all memories and tables together, and as much for all
# garbage collected objects.
awsm run --max-memory 64 program.wasm

# Let a program made for wasm32-wasip1-threads start up to 8 threads.
awsm run --threads 8 program.wasm

# Allow the unfinished proposal shared-everything-threads. Also for serve, validate and compile.
awsm run --shared-everything component.wasm

# Hold 100 files, sockets and the like at once, instead of 1024.
awsm run --max-resources 100 program.wasm
```

`run` calls `_start`, or `main` if there is none. Every command accepts text (`.wat`) as well as binary files. Command components of WASI 0.2 and 0.3 run the same way, and can be given a network and a working directory:

```bash
awsm run --allow-network component.wasm               # sockets and name lookup
awsm run --allow-connect component.wasm               # the same without listening
awsm run --allow-http component.wasm                  # HTTP requests to public hosts
awsm run --allow-http-host example.com component.wasm # HTTP requests to one host
awsm run --allow-http --allow-private-network component.wasm # local addresses too
awsm run --dir ./data::/data --cwd /data component.wasm
```

If a program traps, `awsm` shows the calls that led there, with source lines if the program has DWARF debug information:

```
Error: wasm trap: integer divide by zero
  at math::divide(int, int) (/src/shapes.cc:9:63)
  at _start (0x2b)
```


Exit codes follow wasmtime: the program's own, 134 if it trapped, 1 for other errors and 2 for wrong usage.

## Serving HTTP

`serve` answers HTTP requests with a component of the `wasi:http/service` (0.3) or `wasi:http/proxy` (0.2) world, until it is interrupted. Every request gets a fresh instance. It takes the same options as `run`; `--timeout` and `--fuel` apply to each request, `--timeout` is 30 and `--max-memory` is 256 unless you set them. The instances of all requests together may use 2048 MiB, which `--max-total-memory` changes. `--max-connections` sets how many requests are answered at once, 256 by default, and `--min-rate` how many bytes per second clients must send or receive, 240 by default. `--timeout`, `--max-total-memory` and `--min-rate` take `none` to switch them off. [SECURITY.md](https://github.com/awsm-cr/awsm/blob/main/SECURITY.md#serving) has the details:

```bash
awsm serve service.wasm                                        # on 127.0.0.1:8080
awsm serve --addr 0.0.0.0:80 --env MODE=production service.wasm
```

Components of the `wasi:http/filter` world can change the requests a service gets, and its responses. WASI 0.3 marks this world as unstable. The first filter is the outermost:

```bash
awsm serve --filter auth.wasm --filter compress.wasm service.wasm
```

## Other commands

```bash
awsm validate module.wasm            # a core module or a component
awsm inspect module.wasm             # imports, exports and contents
awsm assemble module.wat             # writes module.wasm, for components too
awsm disassemble module.wasm -o -    # -o FILE, or - for stdout; module.wat unless that exists
awsm compile module.wasm             # validates and re-encodes
awsm component-new module.wasm       # makes a component from a module with guest bindings, or wraps any other
awsm parse-component component.wasm  # counts sections
awsm parse-wit interface.wit         # formats WIT; prints the world of a component
```

`awsm COMMAND --help` lists a command's options.

## Logging

Logs go to stderr: `-v` shows warnings, `-vv` info, `-vvv` debug and `-vvvv` trace messages. `serve` shows warnings without being asked. `--log-file FILE` writes everything as JSON, and `--otlp URL` or `OTLP_ENDPOINT` sends it to an OpenTelemetry collector.

## Conformance

`conformance/wasi/run.cr` runs the prebuilt programs of the official [wasi-testsuite](https://github.com/WebAssembly/wasi-testsuite) for preview 1 and 0.3, which must all pass:

```bash
crystal run conformance/wasi/run.cr -- bin/awsm
```

`conformance/programs/run.cr` compiles the C and Rust programs beside it and fails unless awsm and wasmtime agree on their output, exit code and the files they leave behind:

```bash
crystal run conformance/programs/run.cr -- bin/awsm
```

`conformance/threads/run.cr` runs the official tests of [wasi-threads](https://github.com/WebAssembly/wasi-threads), and C programs that use pthreads, which wasmtime must run the same. Versions such as 43 can, 52 no longer has threads. It needs [wasm-tools](https://github.com/bytecodealliance/wasm-tools) and a [WASI SDK](https://github.com/WebAssembly/wasi-sdk):

```bash
WASI_SDK_PATH=/opt/wasi-sdk crystal run conformance/threads/run.cr -- bin/awsm
```

`conformance/wasmtime/run.cr` compiles the guest programs that wasmtime tests its WASI with, for preview 1, 0.2, 0.3 and `wasi:http`, and checks that each behaves as wasmtime's tests demand. [`cases.cr`](conformance/wasmtime/cases.cr) lists the few that are left out or behave differently, with the reasons. Programs that need more of a host than the command line offers run in [`embedder.cr`](conformance/wasmtime/embedder.cr), which also shows how to use awsm as a library for that. It needs [wasm-tools](https://github.com/bytecodealliance/wasm-tools), and Rust with the `wasm32-wasip1` and `wasm32-wasip2` targets:

```bash
crystal build conformance/wasmtime/embedder.cr -o bin/embedder
crystal run conformance/wasmtime/run.cr -- bin/awsm bin/embedder
```

`conformance/filter/run.cr` compiles a filter and a handler with bindings that wit-bindgen makes from the WIT files of WASI 0.3, and runs them with `awsm serve --filter`. It needs the `wasm32-wasip2` target, too:

```bash
crystal run conformance/filter/run.cr -- bin/awsm WASI_CHECKOUT
```

`conformance/wit/coverage.cr` reads the WIT files of WASI and fails if a function or resource in them has no implementation:

```bash
crystal run conformance/wit/coverage.cr -- WASI_CHECKOUT...
```

## License

MIT — see [LICENSE](LICENSE).
