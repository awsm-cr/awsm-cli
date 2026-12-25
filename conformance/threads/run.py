#!/usr/bin/env python3
"""Runs the official tests of wasi-threads with awsm, and compares awsm to
wasmtime with the C programs beside this file.

Needs a WASI SDK in $WASI_SDK_PATH, wasm-tools, and wasmtime unless that is
turned off with --wasmtime "". wasmtime 43 has threads, 52 no longer does. Only the data of the test repository is used,
none of its scripts.
"""

import argparse
import concurrent.futures
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
REPOSITORY = "https://github.com/WebAssembly/wasi-threads.git"
REVISION = "f8ea03cc0ffbde143415e945497de112f6f9fd53"
TRAPPED = 134


def fetch(work):
    checkout = work / "wasi-threads"
    if not checkout.is_dir():
        subprocess.run(["git", "init", "-q", str(checkout)], check=True)
    git = ["git", "-C", str(checkout)]
    if subprocess.run([*git, "cat-file", "-e", REVISION], stderr=subprocess.DEVNULL).returncode:
        subprocess.run([*git, "fetch", "-q", "--depth", "1", REPOSITORY, REVISION], check=True)
    subprocess.run([*git, "checkout", "-q", "--force", REVISION], check=True)
    return checkout / "test" / "testsuite"


def compile_c(output, *sources):
    compiler = pathlib.Path(os.environ["WASI_SDK_PATH"]) / "bin" / "clang"
    # Threads import the memory. The export is what the older tests need.
    subprocess.run([str(compiler), "--target=wasm32-wasip1-threads", "-pthread", "-O2", "-w",
                    "-Wl,--import-memory,--export-memory,--shared-memory,--max-memory=67108864",
                    *map(str, sources), "-o", str(output)], check=True, timeout=120)


def execute(command, open_input):
    """Exit code and output. The official tests read from an input that never
    has anything."""
    process = subprocess.Popen(command, stdin=subprocess.PIPE if open_input else subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        return process.wait(timeout=60), process.stdout.read(), process.stderr.read()
    except subprocess.TimeoutExpired:
        process.kill()
        return "timed out", process.stdout.read(), process.stderr.read()
    finally:
        if process.stdin:
            process.stdin.close()


def official(source, options):
    module = options.build / f"{source.stem}.wasm"
    if source.suffix == ".c":
        compile_c(module, source, source.parent / "wasi_thread_spawn.S")
    else:
        subprocess.run(["wasm-tools", "parse", str(source), "-o", str(module)], check=True)
    description = source.with_suffix(".json")
    expected = json.loads(description.read_text()).get("exit_code", 0) if description.exists() else 0
    code, _, error = execute([options.awsm, "run", "--threads", "8", str(module)], open_input=True)
    return None if code == expected else f"exit code {code} instead of {expected}\n{error.decode(errors='replace')}"


def program(source, options):
    module = options.build / f"{source.stem}.wasm"
    compile_c(module, source)
    expected = {"exit": (42, b"leaving\n"), "trap": (TRAPPED, b"")}.get(source.stem, (0, b"all is well\n"))
    runtimes = {"awsm": [options.awsm, "run", "--threads", "8"]}
    if options.wasmtime:
        version = subprocess.run([options.wasmtime, "--version"], capture_output=True, text=True).stdout
        major = int(re.search(r"(\d+)\.", version)[1])
        # Shared memories have a switch of their own in newer versions.
        features = "threads=y" if major < 38 else "threads=y,shared-memory=y"
        runtimes["wasmtime"] = [options.wasmtime, "run", "-W", features, "-S", "threads=y"]
    files = {}
    for name, command in runtimes.items():
        data = options.build / f"{source.stem}-{name}"
        data.mkdir()
        code, output, error = execute([*command, "--dir", f"{data}::/data", str(module)], open_input=False)
        if (code, output) != expected:
            return f"{name}: {code} {output!r} instead of {expected}\n{error.decode(errors='replace')}"
        files[name] = {path.name: sorted(path.read_bytes().splitlines()) for path in data.iterdir()}
    return "the files differ" if any(found != files["awsm"] for found in files.values()) else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("awsm")
    parser.add_argument("--wasmtime", default="wasmtime")
    parser.add_argument("--work", type=pathlib.Path, default=HERE / ".work")
    options = parser.parse_args()
    options.awsm = str(pathlib.Path(options.awsm).resolve())
    options.work.mkdir(parents=True, exist_ok=True)
    suite = fetch(options.work)
    tests = [(official, path) for path in sorted([*suite.glob("*.wat"), *suite.glob("*.c")])]
    if len(tests) < 15:
        sys.exit("the tests are incomplete")
    tests += [(program, path) for path in sorted(HERE.glob("*.c"))]
    failed = 0
    with tempfile.TemporaryDirectory() as build, concurrent.futures.ThreadPoolExecutor(4) as pool:
        options.build = pathlib.Path(build)
        outcomes = pool.map(lambda test: test[0](test[1], options), tests)
        for (_, path), problem in zip(tests, outcomes):
            if problem:
                failed += 1
                print(f"FAIL {path.name}\n     {problem.strip()}")
    print(f"{len(tests) - failed}/{len(tests)}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
