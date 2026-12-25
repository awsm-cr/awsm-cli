#!/usr/bin/env python3
"""Runs the guest programs that wasmtime tests its WASI with against awsm.

Every program must behave as wasmtime's own tests demand: programs check most
things themselves and exit with 0; CASES has the rest. Needs wasm-tools, and
cargo and rustc with the wasm32-wasip1 and wasm32-wasip2 targets.
"""
import argparse
import concurrent.futures
import os
import pathlib
import sys
import tempfile

import build
from cases import CASES, DIFFERENT, EITHER, EXCLUDED, Case, Tools
from harness import Failed

HERE = pathlib.Path(__file__).resolve().parent


def check(tools, name, timeout):
    """What is wrong with how awsm runs the program, or None. Programs in
    DIFFERENT have to fail for the known reason, except that those in EITHER may
    pass."""
    error = attempt(tools, name, timeout)
    if name not in DIFFERENT:
        return error
    if error is None:
        return None if name in EITHER else "behaves as in wasmtime now: remove it from DIFFERENT"
    return None if DIFFERENT[name][1].decode() in error else error


def attempt(tools, name, timeout):
    with tempfile.TemporaryDirectory(prefix=f"awsm-{name}-") as directory:
        try:
            CASES.get(name, Case()).check(tools, name, tools.modules[name], pathlib.Path(directory), timeout)
        except Failed as failure:
            return str(failure)
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("cli", help="awsm executable")
    parser.add_argument("embedder", help="executable built from embedder.cr")
    parser.add_argument("--wasm-tools", default="wasm-tools", help="wasm-tools executable")
    parser.add_argument("--work", type=pathlib.Path, default=HERE / ".work")
    parser.add_argument("--filter", default="", help="only programs whose name contains this")
    parser.add_argument("--timeout", type=float, default=30)
    parser.add_argument("-j", type=int, default=os.cpu_count())
    options = parser.parse_args()
    known = build.fetch(options.work.resolve())
    if stale := (set(CASES) | set(DIFFERENT) | set(EXCLUDED)) - known:
        sys.exit(f"there are no programs {sorted(stale)}")
    names = sorted(name for name in known - set(EXCLUDED) if options.filter in name)
    companions = {other for name in names for other in getattr(CASES.get(name), "companions", [])}
    modules = build.build(options.work.resolve(), sorted(companions.union(names)), options.wasm_tools)
    tools = Tools(*[str(pathlib.Path(path).resolve()) for path in (options.cli, options.embedder)], modules)
    failed = 0
    with concurrent.futures.ThreadPoolExecutor(options.j) as pool:
        outcomes = pool.map(lambda name: check(tools, name, options.timeout), names)
        for name, error in zip(names, outcomes):
            if error:
                failed += 1
                print(f"FAIL {name}\n     " + error.strip()[:4000].replace("\n", "\n     "))
    different = len(set(names) & set(DIFFERENT))
    print(f"{len(names) - failed}/{len(names)} programs behave as expected, {different} of them differently than in wasmtime")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
