#!/usr/bin/env python3
"""Runs a filter that wit-bindgen made from the WIT files of WASI 0.3 with
`awsm serve --filter`.

Needs a checkout of WASI, and cargo and rustc with the wasm32-wasip2 target.
"""
import argparse
import os
import pathlib
import shutil
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "wasmtime"))
from harness import Service, expect  # noqa: E402

CONTENT = b"hello " * 20_000


def build(wasi, work):
    """Compiles the components and returns the paths of the handler and the filter."""
    shutil.rmtree(work / "wit", ignore_errors=True)
    shutil.copytree(HERE / "examples", work / "examples", dirs_exist_ok=True)
    (work / "src").mkdir(exist_ok=True)
    (work / "src/lib.rs").write_text("")
    for name in ["Cargo.toml", "Cargo.lock"]:
        shutil.copy2(HERE / name, work)
    for package in ["http", "cli", "clocks", "filesystem", "random", "sockets"]:
        target = work / "wit" if package == "http" else work / "wit/deps" / package
        target.mkdir(parents=True, exist_ok=True)
        for path in (wasi / "proposals" / package / "wit").glob("*.wit"):
            shutil.copy2(path, target)
    environment = {**os.environ, "CARGO_TARGET_DIR": str(work / "target")}
    subprocess.run(["cargo", "build", "--quiet", "--locked", "--examples", "--target", "wasm32-wasip2"],
                   cwd=work, env=environment, check=True, timeout=900)
    return [work / f"target/wasm32-wasip2/debug/examples/{name}.wasm" for name in ("echo", "filter")]


def check(cli, handler, filters):
    options = [option for path in filters for option in ("--filter", str(path))]
    service = Service(cli, handler, options, 20)
    try:
        response = service.request("POST", "/", [("foo", "bar")], CONTENT)
        expect(response.status == 200, f"status {response.status}")
        phases = [value for name, value in response.getheaders() if name == "x-phase"]
        expect(phases == ["request"] * len(filters) + ["response"] * len(filters), f"phases {phases}")
        expect(response.getheader("foo") == "bar", "a header is lost")
        expect(response.content == (CONTENT.upper() if filters else CONTENT), f"{len(response.content)} bytes of content")
        # Without the filter, these paths are nothing special.
        for path, status in [("/denied", 403), ("/error", 500)]:
            found = service.request(path=path).status
            expect(found == (status if filters else 200), f"{path}: status {found}")
        service.stop()
    finally:
        service.kill()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("cli", help="awsm executable")
    parser.add_argument("wasi", type=pathlib.Path, help="checkout of WASI 0.3")
    parser.add_argument("--work", type=pathlib.Path, default=HERE / ".work")
    options = parser.parse_args()
    options.work.mkdir(parents=True, exist_ok=True)
    handler, component = build(options.wasi.resolve(), options.work.resolve())
    for count in range(3):
        check(str(pathlib.Path(options.cli).resolve()), handler, [component] * count)
        print(f"{count} filters: ok")


if __name__ == "__main__":
    main()
