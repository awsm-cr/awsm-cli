# Runs a filter that wit-bindgen made from the WIT files of WASI 0.3 with
# `awsm serve --filter`.
#
#     crystal run conformance/filter/run.cr -- bin/awsm WASI
#
# WASI is a checkout of WebAssembly/WASI. Needs cargo and rustc with the wasm32-wasip2
# target.
require "awsm-ast/conformance/driver"
require "../support/service"
require "../support/workspace"

PACKAGES = %w(http cli clocks filesystem random sockets)
CONTENT  = "hello " * 20_000

# Compiles the components, and returns the paths of the handler and the filter.
def build(wasi : String, work : String) : {String, String}
  files = PACKAGES.flat_map do |package|
    found = Dir.glob(File.join(wasi, "proposals", package, "wit", "*.wit")).sort!
    Driver.fail("#{wasi} has no WIT files of #{package}") if found.empty?
    found.map { |path| {path, package == "http" ? "wit" : "wit/deps/#{package}"} }
  end
  # Everything there is compiled, so other files need another place.
  digest = Digest::SHA256.new
  files.each { |path, _| digest.update(path.lchop(wasi)).file(path) }
  package = File.join(work, digest.hexfinal[0, 12])
  files.each { |path, place| Workspace.copy(path, File.join(package, place, File.basename(path))) }
  %w(Cargo.toml Cargo.lock examples/echo.rs examples/filter.rs).each { |name| Workspace.copy(File.join(__DIR__, name), File.join(package, name)) }
  Workspace.write(File.join(package, "src/lib.rs"), "")
  Driver.run!("cargo", %w(build --quiet --locked --examples --target wasm32-wasip2), chdir: package,
    env: {"CARGO_TARGET_DIR" => File.join(work, "target")}, timeout: 15.minutes)
  {"echo", "filter"}.map { |name| File.join(work, "target/wasm32-wasip2/debug/examples/#{name}.wasm") }
end

def check(cli : String, handler : String, filters : Array(String)) : Nil
  options = filters.flat_map { |path| ["--filter", path] } << handler
  Service.run(cli, options, 20.seconds) do |service|
    response = service.request("POST", "/", [{"foo", "bar"}], CONTENT.to_slice)
    expect(response.status == 200, "status #{response.status}")
    phases = response.head.all("x-phase")
    expect(phases == ["request"] * filters.size + ["response"] * filters.size, "phases #{phases}")
    expect(response["foo"]? == "bar", "a header is lost")
    expect(response.text == (filters.empty? ? CONTENT : CONTENT.upcase) && !response.cut_short?, "#{response.content.size} bytes of content")
    # Without the filter, these paths are nothing special.
    { {"/denied", 403}, {"/error", 500} }.each do |target, status|
      found = service.request("GET", target).status
      expect(found == (filters.empty? ? 200 : status), "#{target}: status #{found}")
    end
    service.stop
  end
end

work = File.join(__DIR__, ".work")
parser = OptionParser.new do |options|
  options.banner = "Usage: run AWSM WASI [options]"
  options.on("--work DIRECTORY", "where the components are compiled") { |directory| work = directory }
end
parser.parse
Driver.fail(parser.to_s) unless ARGV.size == 2
cli, wasi = ARGV.map { |path| File.realpath(path) }
handler, filter = Driver.locked(work) { |place| build(wasi, place) }
3.times do |count|
  check(cli, handler, [filter] * count)
  puts "#{count} filters: ok"
rescue failure : Failed
  Driver.fail("#{count} filters: #{failure.message}")
end
