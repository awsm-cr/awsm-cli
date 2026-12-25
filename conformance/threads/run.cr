# Runs the official tests of wasi-threads with awsm, and compares awsm to wasmtime with
# the C programs beside this file.
#
#     WASI_SDK_PATH=/opt/wasi-sdk crystal run conformance/threads/run.cr -- bin/awsm
#
# Needs a WASI SDK, wasm-tools (or WASM_TOOLS), and wasmtime (or WASMTIME) unless
# `--without-wasmtime` is given. wasmtime 43 has threads, 52 no longer does. Only the data
# of the test repository is used, none of its scripts.
require "awsm-ast/conformance/driver"
require "json"
require "../support/guest"
require "../support/workspace"

SUITE   = {"WebAssembly/wasi-threads", "f8ea03cc0ffbde143415e945497de112f6f9fd53"}
TRAPPED = 134
# Exit code and output of the programs that do not end well.
ENDINGS = {"exit" => {42, "leaving\n"}, "trap" => {TRAPPED, ""}}

without_wasmtime, work = false, File.join(__DIR__, ".work")
parser = OptionParser.new do |options|
  options.banner = "Usage: run AWSM [options]"
  options.on("--without-wasmtime", "only check awsm") { without_wasmtime = true }
  options.on("--work DIRECTORY", "where the tests go") { |directory| work = directory }
end
parser.parse
cli = File.expand_path(ARGV[0]? || Driver.fail(parser.to_s))
TOOLS = Driver.tool("WASM_TOOLS", "wasm-tools")
CLANG = File.join(ENV["WASI_SDK_PATH"]? || Driver.fail("WASI_SDK_PATH is not set"), "bin", "clang")

# The command that runs programs with threads in wasmtime.
def wasmtime_command : Array(String)
  wasmtime = Driver.tool("WASMTIME", "wasmtime")
  version = Driver.run!(wasmtime, ["--version"]).output.match!(/(\d+)\./)[1].to_i
  # Shared memories have a switch of their own in newer versions.
  [wasmtime, "run", "-W", version < 38 ? "threads=y" : "threads=y,shared-memory=y", "-S", "threads=y"]
end

def compile(output : String, *sources : String) : Nil
  # Threads import the memory. The export is what the older tests need.
  Driver.run!(CLANG, ["--target=wasm32-wasip1-threads", "-pthread", "-O2", "-w",
                      "-Wl,--import-memory,--export-memory,--shared-memory,--max-memory=67108864", *sources, "-o", output], timeout: 2.minutes)
end

# Runs a test of the repository.
def official(source : String, directory : String, awsm : Array(String)) : Nil
  program = File.join(directory, "#{File.basename(source)}.wasm")
  if source.ends_with?(".c")
    compile(program, source, File.join(File.dirname(source), "wasi_thread_spawn.S"))
  else
    Driver.run!(TOOLS, ["parse", source, "-o", program])
  end
  description = source.rchop(File.extname(source)) + ".json"
  expected = File.exists?(description) ? JSON.parse(File.read(description))["exit_code"]?.try(&.as_i) || 0 : 0
  guest = Guest.new(awsm + [program], 1.minute)
  begin
    # The tests read from an input that never has anything.
    code = guest.wait(close_input: false)
    expect(code == expected, "exit code #{code || "none"} instead of #{expected}\n#{guest}")
  ensure
    guest.kill
  end
end

# Runs a program in every runtime, which must do the same.
def program(source : String, directory : String, runtimes : Hash(String, Array(String))) : Nil
  name = File.basename(source, ".c")
  program = File.join(directory, "#{name}.wasm")
  compile(program, source)
  expected = ENDINGS.fetch(name, {0, "all is well\n"})
  files = runtimes.map do |runtime, command|
    data = File.join(directory, "#{name}-#{runtime}")
    Dir.mkdir(data)
    guest = Guest.run(command + ["--dir", "#{data}::/data", program], 1.minute)
    found = {guest.code, String.new(guest.output.bytes)}
    expect(found == expected, "#{runtime}: #{found} instead of #{expected}\n#{guest}")
    # Threads write their lines in any order.
    Workspace.tree(data).transform_values { |(type, content)| {type, content.try { |bytes| String.new(bytes).lines.sort! }} }
  end
  expect(files.uniq.size == 1, "the files differ: #{files.join(" and ")}")
end

suite = File.join(Driver.locked(work) { |place| Driver.checkout(place, *SUITE) }, "test", "testsuite")
tests = Dir.glob(File.join(suite, "*.{wat,c}")).sort!
Driver.fail("the tests are incomplete") if tests.size < 15
programs = Dir.glob(File.join(__DIR__, "*.c")).sort!
Driver.fail("there are no programs") if programs.empty?
runtimes = {"awsm" => [cli, "run", "--threads", "8"]}
runtimes["wasmtime"] = wasmtime_command unless without_wasmtime
space = Workspace.create(work)
problems = Driver.map(tests + programs, 4) do |source|
  tests.includes?(source) ? official(source, space, runtimes["awsm"]) : program(source, space, runtimes)
  nil
rescue failure : Failed
  "FAIL #{File.basename(source)}\n     #{failure.message.to_s.strip}"
end
problems.compact.each { |problem| puts problem }
puts "#{problems.count(&.nil?)}/#{problems.size}"
exit 1 unless problems.all?(&.nil?)
