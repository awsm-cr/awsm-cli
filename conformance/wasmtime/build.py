"""Fetches and compiles the guest programs that wasmtime tests its WASI with.

They come from wasmtime's repository, pinned in REVISION. Only the sources of
the guests and the WIT files are used; none of its scripts or manifests are.
"""
import os
import pathlib
import re
import shutil
import subprocess

from harness import expect

HERE = pathlib.Path(__file__).resolve().parent
REPOSITORY = "https://github.com/bytecodealliance/wasmtime.git"
REVISION = "f2806c6e85233af950703a0b7df4a804458563ed"  # v52.0.1
DIRECTORIES = ["crates/test-programs/src", "crates/wasi-http/wit", "crates/wasi-http/src/p3/wit", "crates/wasi/src/p2/wit", "crates/wasi/src/p3/wit",
               "crates/wasi-config/wit", "crates/wasi-keyvalue/wit"]

# What is changed in programs so that they test awsm and not a setting of wasmtime's tests.
ADAPTED = {
    # wasmtime's tests make the host forbid this header, which means nothing. Another one is forbidden everywhere.
    **dict.fromkeys(["p2_http_outbound_request_invalid_header", "p3_http_outbound_request_invalid_header"],
                    [("custom-forbidden-header", "upgrade"), ("Custom-Forbidden-Header", "Upgrade")]),
    # The program wants to know what happens if the server speaks HTTP/2. awsm refuses the method before it gets to
    # that: a CONNECT is for a tunnel, which WASI has no API for, and has a target without a path (RFC 9110, 9.3.6).
    **dict.fromkeys(["p2_http_outbound_request_invalid_version", "p3_http_outbound_request_invalid_version"],
                    [("Method::Connect", "Method::Get")]),
}


def git(checkout, *arguments):
    subprocess.run(["git", "-C", checkout, *arguments], check=True, stdout=subprocess.DEVNULL, timeout=300)


def fetch(work):
    """Checks the sources out and returns the names of all programs."""
    checkout = work / "wasmtime"
    if not (checkout / ".git").exists():
        checkout.mkdir(parents=True, exist_ok=True)
        git(checkout, "init", "-q")
        git(checkout, "remote", "add", "origin", REPOSITORY)
        git(checkout, "fetch", "-q", "--depth", "1", "--filter=blob:none", "origin", REVISION)
    git(checkout, "sparse-checkout", "set", *DIRECTORIES)
    git(checkout, "-c", "advice.detachedHead=false", "checkout", "-q", "--force", REVISION)
    return {path.stem for path in (checkout / "crates/test-programs/src/bin").glob("p[123]_*.rs")}


def without_tls(text):
    """Drops the bindings of proposals that no program needs."""
    text = re.sub(r"pub mod (nn|tls);\n", "", text)
    text = re.sub(r"\n *include wasi:tls/[^\n]*", "", text)
    text = re.sub(r"\n *\"\.\./wasi-tls/[^\n]*", "", text)
    text = re.sub(r"\nimpl std::(fmt::Display|error::Error) for wasi::tls::.*?(\{\}|\n\})\n", "", text, flags=re.S)
    return text.replace('"cli-exit-with-code", "tls"', '"cli-exit-with-code"')


def prepare(checkout, names):
    """Assembles a package of the wanted programs next to the WIT files."""
    package = checkout / "crates/awsm-guests"
    source = checkout / "crates/test-programs/src"
    shutil.rmtree(package / "src", ignore_errors=True)
    shutil.copytree(source, package / "src", ignore=shutil.ignore_patterns("bin", "nn.rs", "tls.rs"))
    (package / "src/bin").mkdir()
    for name in names:
        text = (source / f"bin/{name}.rs").read_text()
        for old, new in ADAPTED.get(name, []):
            expect(old in text, f"{name} does not contain {old}")
            text = text.replace(old, new)
        (package / f"src/bin/{name}.rs").write_text(text)
    for path in [package / "src/lib.rs", package / "src/p3/mod.rs"]:
        path.write_text(without_tls(path.read_text()))
    for name in ["Cargo.toml", "Cargo.lock"]:
        shutil.copy2(HERE / name, package)
    return package


def build(work, names, wasm_tools):
    """Compiles programs and returns their paths by name: core modules for
    preview 1, components for the others.

    rustc's linker cannot encode imports that have names of their own, so
    wasm-tools makes the components that have any."""
    named = [name for name in names if name.endswith("_named_imports")]
    package = prepare(work / "wasmtime", names)
    built = {}
    for target, chosen, flags in [
        ("wasm32-wasip1", [name for name in names if name.startswith("p1_")], ""),
        ("wasm32-wasip2", [name for name in names if not name.startswith("p1_") and name not in named], ""),
        ("wasm32-wasip2", named, " -Clink-arg=--skip-wit-component"),
    ]:
        if not chosen:
            continue
        command = ["cargo", "build", "--quiet", "--locked", "--ignore-rust-version", "--target", target]
        for name in chosen:
            command += ["--bin", name]
        environment = {**os.environ, "CARGO_TARGET_DIR": str(work / "target"), "RUSTFLAGS": "-Awarnings" + flags}
        subprocess.run(command, cwd=package, env=environment, check=True, timeout=1500)
        built.update({name: work / "target" / target / "debug" / f"{name}.wasm" for name in chosen})
    for name in named:
        component = work / f"{name}.wasm"
        subprocess.run([wasm_tools, "component", "new", built[name], "-o", component], check=True, timeout=60)
        built[name] = component
    return built
