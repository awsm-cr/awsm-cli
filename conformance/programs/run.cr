# Compiles the C and Rust programs beside this file for WASI preview 1, and checks that
# awsm and wasmtime agree on their output, exit code and files.
#
#     crystal run conformance/programs/run.cr -- bin/awsm
#
# Needs rustc with the wasm32-wasip1 target, wasmtime (or WASMTIME), and a C compiler for
# WASI in WASI_CC (`zig cc -target wasm32-wasi` by default).
require "awsm-ast/conformance/driver"
require "../support/guest"
require "../support/workspace"

ARGUMENTS = ["one", "--two", "", "drei ü"]
INPUT     = "first line\nsecond line"
TRAPPED   = 134

# What a program did, by aspect. How a trap is described is each runtime's own, so that is
# apart.
record Observation, aspects : Hash(String, String), trap : String

def compile(source : String, output : String) : Nil
  command = if source.ends_with?(".rs")
              %w(rustc --edition=2021 --target=wasm32-wasip1 -O)
            else
              Process.parse_arguments(ENV["WASI_CC"]?.presence || "zig cc -target wasm32-wasi") << "-O1"
            end
  Driver.run!(command.first, command.skip(1) + [source, "-o", output], timeout: 5.minutes)
end

def observe(runtime : String, program : String, directory : String) : Observation
  data = File.join(directory, "data")
  Dir.mkdir_p(data)
  File.write(File.join(directory, "secret"), "outside the sandbox")
  File.write(File.join(data, "input.txt"), "from the host\n")
  File.symlink("../secret", File.join(data, "outside"))
  command = [runtime, "run", "--env", "GREETING=hi there", "--dir", "#{data}::/data", program] + ARGUMENTS
  guest = Guest.run(command, 1.minute, INPUT.to_slice)
  errors, trap = String.new(guest.errors.bytes), ""
  if guest.code == TRAPPED && (start = errors.rindex(/^Error: /m))
    errors, trap = errors[0...start], errors[start..]
  end
  Observation.new({
    "exit code" => (guest.code || "ended by a signal").to_s,
    "stdout"    => String.new(guest.output.bytes),
    "stderr"    => errors,
    "files"     => Workspace.tree(data).map { |name, (type, content)| "#{name}: #{type} #{content.try { |bytes| String.new(bytes) }.inspect}" }.sort!.join('\n'),
  }, trap)
end

# What the runtimes disagree on, in words.
def compare(source : String, awsm : String, wasmtime : String, directory : String) : Array(String)
  Dir.mkdir_p(directory)
  program = File.join(directory, "program.wasm")
  compile(source, program)
  expected = observe(wasmtime, program, File.join(directory, "wasmtime"))
  actual = observe(awsm, program, File.join(directory, "awsm"))
  different = expected.aspects.compact_map do |aspect, value|
    "#{aspect}\n    wasmtime: #{value.inspect}\n    awsm:     #{actual.aspects[aspect].inspect}" unless value == actual.aspects[aspect]
  end
  different << "trap\n    wasmtime: #{expected.trap.inspect}\n    awsm:     #{actual.trap.inspect}" unless different.empty?
  different
rescue failure : Failed
  [failure.message.to_s]
end

work = File.join(__DIR__, ".work")
parser = OptionParser.new do |options|
  options.banner = "Usage: run AWSM [options]"
  options.on("--work DIRECTORY", "where the programs run") { |directory| work = directory }
end
parser.parse
awsm = File.expand_path(ARGV[0]? || Driver.fail(parser.to_s))
wasmtime = Driver.tool("WASMTIME", "wasmtime")
sources = Dir.glob(File.join(__DIR__, "*.{c,rs}")).sort!
Driver.fail("there are no programs") if sources.empty?
space = Workspace.create(work)
results = Driver.map(sources, 4) { |source| compare(source, awsm, wasmtime, File.join(space, File.basename(source))) }
sources.zip(results) do |source, different|
  puts "#{different.empty? ? "ok  " : "FAIL"} #{File.basename(source)}"
  different.each { |aspect| puts "  #{aspect}" }
end
puts "#{results.count(&.empty?)}/#{sources.size} programs match wasmtime"
exit 1 unless results.all?(&.empty?)
