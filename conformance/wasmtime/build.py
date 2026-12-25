"""Fetches and compiles the guest programs that wasmtime tests its WASI with.

They come from wasmtime's repository, pinned in REVISION. Only the sources of
the guests and the WIT files are used; none of its scripts or manifests are.
"""
import os
import pathlib
import re
import shutil
import subprocess

HERE = pathlib.Path(__file__).resolve().parent
REPOSITORY = "https://github.com/bytecodealliance/wasmtime.git"
REVISION = "f2806c6e85233af950703a0b7df4a804458563ed"  # v52.0.1
DIRECTORIES = ["crates/test-programs/src", "crates/wasi-http/wit", "crates/wasi-http/src/p3/wit", "crates/wasi/src/p2/wit", "crates/wasi/src/p3/wit"]


def git(checkout, *arguments):
    subprocess.run(["git", "-C", checkout, *arguments], check=True, stdout=subprocess.DEVNULL, timeout=300)


def fetch(work):
    """Checks the sources out and returns the names of all programs."""
    checkout = work / "wasmtime"
    if not (checkout / ".git").exists():
        checkout.mkdir(parents=True, exist_ok=True)
        git(checkout, "init", "-q")
        git(checkout, "remote", "add", "origin", REPOSITORY)
        git(checkout, "sparse-checkout", "set", *DIRECTORIES)
        git(checkout, "fetch", "-q", "--depth", "1", "--filter=blob:none", "origin", REVISION)
    git(checkout, "-c", "advice.detachedHead=false", "checkout", "-q", "--force", REVISION)
    return {path.stem for path in (checkout / "crates/test-programs/src/bin").glob("p[123]_*.rs")}


def without_other_proposals(text):
    """Drops the bindings of proposals that are not part of WASI itself."""
    text = re.sub(r"pub mod (nn|tls);\n", "", text)
    text = re.sub(r"\n *include wasi:(config|keyvalue|tls)/[^\n]*", "", text)
    text = re.sub(r"\n *\"\.\./wasi-(config|keyvalue|tls)/[^\n]*", "", text)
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
        shutil.copy2(source / f"bin/{name}.rs", package / "src/bin")
    for path in [package / "src/lib.rs", package / "src/p3/mod.rs"]:
        path.write_text(without_other_proposals(path.read_text()))
    for name in ["Cargo.toml", "Cargo.lock"]:
        shutil.copy2(HERE / name, package)
    return package


def build(work, names):
    """Compiles programs and returns their paths by name: core modules for
    preview 1, components for the others."""
    package = prepare(work / "wasmtime", names)
    built = {}
    for target, prefix in [("wasm32-wasip1", "p1_"), ("wasm32-wasip2", ("p2_", "p3_"))]:
        chosen = [name for name in names if name.startswith(prefix)]
        if not chosen:
            continue
        command = ["cargo", "build", "--quiet", "--locked", "--ignore-rust-version", "--target", target]
        for name in chosen:
            command += ["--bin", name]
        environment = {**os.environ, "CARGO_TARGET_DIR": str(work / "target"), "RUSTFLAGS": "-Awarnings"}
        subprocess.run(command, cwd=package, env=environment, check=True, timeout=1500)
        built.update({name: work / "target" / target / "debug" / f"{name}.wasm" for name in chosen})
    return built
