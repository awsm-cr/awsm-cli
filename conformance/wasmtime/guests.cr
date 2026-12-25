require "awsm-ast/conformance/driver"
require "../support/workspace"

# Fetches and compiles the guest programs that wasmtime tests its WASI with.
#
# They come from wasmtime's repository, pinned in `REVISION`. Only the sources of the
# guests and the WIT files are used; none of its scripts or manifests are.
class Guests
  REVISION    = "f2806c6e85233af950703a0b7df4a804458563ed" # v52.0.1
  SOURCES     = "crates/test-programs/src"
  DIRECTORIES = [SOURCES, "crates/wasi-http/wit", "crates/wasi-http/src/p3/wit", "crates/wasi/src/p2/wit", "crates/wasi/src/p3/wit",
                 "crates/wasi-config/wit", "crates/wasi-keyvalue/wit"]
  # Modules of the sources that belong to other proposals.
  UNUSED = %w(nn.rs tls.rs)

  # What is changed in programs so that they test awsm and not a setting of wasmtime's tests.
  ADAPTED = {
    # wasmtime's tests make the host forbid this header, which means nothing. Another one is forbidden everywhere.
    "http_outbound_request_invalid_header" => {"custom-forbidden-header" => "upgrade", "Custom-Forbidden-Header" => "Upgrade"},
    # The program wants to know what happens if the server speaks HTTP/2. awsm refuses the method before it gets to
    # that: a CONNECT is for a tunnel, which WASI has no API for, and has a target without a path (RFC 9110, 9.3.6).
    "http_outbound_request_invalid_version" => {"Method::Connect" => "Method::Get"},
  }

  # Names of all programs.
  getter names : Set(String)

  def initialize(@work : String)
    @checkout = Driver.checkout(@work, "bytecodealliance/wasmtime", REVISION, DIRECTORIES)
    @names = Dir.glob(File.join(@checkout, SOURCES, "bin", "p[123]_*.rs")).map { |path| File.basename(path, ".rs") }.to_set
    Driver.fail("the programs are incomplete") if @names.size < 100
  end

  # Compiles programs and returns their paths by name: core modules for preview 1,
  # components for the others.
  #
  # rustc's linker cannot encode imports that have names of their own, so wasm-tools
  # makes the components that have any.
  def build(chosen : Enumerable(String), wasm_tools : String) : Hash(String, String)
    package = prepare(chosen)
    named, others = chosen.partition(&.ends_with?("_named_imports"))
    first, later = others.partition(&.starts_with?("p1_"))
    built = compile(package, "wasm32-wasip1", first).merge(compile(package, "wasm32-wasip2", later))
    compile(package, "wasm32-wasip2", named, " -Clink-arg=--skip-wit-component").each do |name, path|
      built[name] = File.join(@work, "#{name}.wasm")
      Driver.run!(wasm_tools, ["component", "new", path, "-o", built[name]], timeout: 1.minute)
    end
    built
  end

  private def compile(package : String, target : String, names : Array(String), flags : String = "") : Hash(String, String)
    return {} of String => String if names.empty?
    Driver.run!("cargo", %w(build --quiet --locked --ignore-rust-version --target) + [target] + names.flat_map { |name| ["--bin", name] },
      chdir: package, env: {"CARGO_TARGET_DIR" => File.join(@work, "target"), "RUSTFLAGS" => "-Awarnings#{flags}"}, timeout: 25.minutes)
    names.to_h { |name| {name, File.join(@work, "target", target, "debug", "#{name}.wasm")} }
  end

  # Assembles a package of the programs next to the WIT files, and returns its path.
  private def prepare(chosen : Enumerable(String)) : String
    package, sources = File.join(@checkout, "crates/awsm-guests"), File.join(@checkout, SOURCES)
    Dir.glob(File.join(sources, "**", "*")) do |path|
      name = path.lchop(sources).lchop('/')
      next if File.directory?(path) || name.starts_with?("bin/") || name.in?(UNUSED)
      if name.in?("lib.rs", "p3/mod.rs")
        Workspace.write(File.join(package, "src", name), without_tls(File.read(path)))
      else
        Workspace.copy(path, File.join(package, "src", name))
      end
    end
    chosen.each { |name| Workspace.write(File.join(package, "src/bin/#{name}.rs"), adapt(name, File.read(File.join(sources, "bin/#{name}.rs")))) }
    %w(Cargo.toml Cargo.lock).each { |name| Workspace.copy(File.join(__DIR__, name), File.join(package, name)) }
    package
  end

  private def adapt(name : String, text : String) : String
    ADAPTED[name.partition('_')[2]]?.try &.each do |old, new|
      Driver.fail("#{name} does not contain #{old}") unless text.includes?(old)
      text = text.gsub(old, new)
    end
    text
  end

  # Drops the bindings of proposals that no program needs.
  private def without_tls(text : String) : String
    text.gsub(/pub mod (nn|tls);\n/, "")
      .gsub(/\n *include wasi:tls\/[^\n]*/, "")
      .gsub(/\n *"\.\.\/wasi-tls\/[^\n]*/, "")
      .gsub(/\nimpl std::(fmt::Display|error::Error) for wasi::tls::.*?(\{\}|\n\})\n/m, "")
      .gsub(%("cli-exit-with-code", "tls"), %("cli-exit-with-code"))
  end
end
