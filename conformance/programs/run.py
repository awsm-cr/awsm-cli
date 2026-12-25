#!/usr/bin/env python3
"""Compiles the C and Rust programs beside this file for WASI preview 1 and
checks that awsm and wasmtime agree on their output, exit code and files.

Needs rustc with the wasm32-wasip1 target, wasmtime, and a C compiler for WASI
in $WASI_CC (default: zig cc -target wasm32-wasi).
"""

import argparse
import concurrent.futures
import os
import pathlib
import shlex
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
OPTIONS = ["--env", "GREETING=hi there"]
ARGUMENTS = ["one", "--two", "", "drei ü"]
STDIN = b"first line\nsecond line"
TRAPPED = 134


def compile_program(source, output):
    if source.suffix == ".rs":
        command = ["rustc", "--edition=2021", "--target=wasm32-wasip1", "-O"]
    else:
        command = shlex.split(os.environ.get("WASI_CC", "zig cc -target wasm32-wasi")) + ["-O1"]
    subprocess.run([*command, str(source), "-o", str(output)], check=True, timeout=300)


def tree(root):
    """Every path under root with its type and content."""
    found = {}
    for path in sorted(root.rglob("*")):
        name = str(path.relative_to(root))
        if path.is_symlink():
            found[name] = ("link", os.readlink(path))
        elif path.is_dir():
            found[name] = ("directory", None)
        else:
            found[name] = ("file", path.read_bytes())
    return found


def observe(runtime, module, work):
    data = work / "data"
    data.mkdir(parents=True)
    (work / "secret").write_text("outside the sandbox")
    (data / "input.txt").write_text("from the host\n")
    (data / "outside").symlink_to("../secret")
    command = [runtime, "run", *OPTIONS, "--dir", f"{data}::/data", str(module), *ARGUMENTS]
    result = subprocess.run(command, input=STDIN, capture_output=True, timeout=60)
    stderr, trap = result.stderr, b""
    if result.returncode == TRAPPED:
        # How a trap is described is each runtime's own.
        start = (b"\n" + stderr).rfind(b"\nError: ")
        stderr, trap = stderr[:start], stderr[start:]
    return {"exit code": result.returncode, "stdout": result.stdout, "stderr": stderr, "files": tree(data)}, trap


def compare(source, awsm, wasmtime, work):
    """What the runtimes disagree on: {aspect: (wasmtime's, awsm's)}. Tells
    about traps as well if there is anything."""
    work.mkdir()
    module = work / "program.wasm"
    compile_program(source, module)
    expected, expected_trap = observe(wasmtime, module, work / "wasmtime")
    actual, trap = observe(awsm, module, work / "awsm")
    different = {key: (expected[key], actual[key]) for key in expected if expected[key] != actual[key]}
    return {**different, "trap": (expected_trap, trap)} if different else {}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("awsm")
    parser.add_argument("--wasmtime", default="wasmtime")
    options = parser.parse_args()
    awsm = str(pathlib.Path(options.awsm).resolve())
    sources = sorted([*HERE.glob("*.c"), *HERE.glob("*.rs")])
    failed = 0
    with tempfile.TemporaryDirectory() as directory, concurrent.futures.ThreadPoolExecutor(4) as pool:
        work = pathlib.Path(directory)
        results = pool.map(lambda source: compare(source, awsm, options.wasmtime, work / source.name), sources)
        for source, different in zip(sources, results):
            print(f"{'FAIL' if different else 'ok  '} {source.name}")
            for key, (expected, actual) in different.items():
                print(f"  {key}\n    wasmtime: {expected!r}\n    awsm:     {actual!r}")
            failed += bool(different)
    print(f"{len(sources) - failed}/{len(sources)} programs match wasmtime")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
