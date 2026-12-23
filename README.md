# awsm-cli

[![CI](https://github.com/awsm-cr/awsm-cli/actions/workflows/ci.yml/badge.svg)](https://github.com/awsm-cr/awsm-cli/actions/workflows/ci.yml)

Standalone command-line interface for running, inspecting, and validating WebAssembly modules and components with [`awsm`](https://github.com/awsm-cr/awsm).

## Installation & Build

```bash
git clone https://github.com/awsm-cr/awsm-cli.git
cd awsm-cli
shards build --release --no-debug
./bin/awsm --help
```

## Usage

```bash
# Run a WebAssembly module or component
./bin/awsm run -i program.wasm -- arg1 arg2

# Preopen a host directory and pass environment variables
./bin/awsm run -i program.wasm --dir /tmp --env DEBUG=1
```

## License

MIT — see [LICENSE](LICENSE).
