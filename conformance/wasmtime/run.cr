# Runs the guest programs that wasmtime tests its WASI with against awsm.
#
#     crystal build conformance/wasmtime/embedder.cr -o bin/embedder
#     crystal run conformance/wasmtime/run.cr -- bin/awsm bin/embedder
#
# Every program must behave as wasmtime's own tests demand: programs check most things
# themselves and exit with 0; `Cases` has the rest. Needs wasm-tools (or WASM_TOOLS), and
# cargo and rustc with the wasm32-wasip1 and wasm32-wasip2 targets.
require "awsm-ast/conformance/driver"
require "./cases"
require "./guests"

# What is wrong with how awsm runs a program. Those in `Cases::DIFFERENT` have to fail for
# the known reason.
def check(setting : Setting) : String?
  error = begin
    Dir.mkdir(setting.root)
    Cases::ALL.fetch(setting.name) { Case.new }.check(setting)
  rescue failure : Failed
    failure.message.to_s
  end
  return error unless different = Cases::DIFFERENT[setting.name]?
  if error.nil?
    "behaves as in wasmtime now: remove it from DIFFERENT" if different.certain
  elsif !error.includes?(different.report)
    error
  end
end

filter, timeout, jobs, work = "", 30.seconds, System.cpu_count.to_i, File.join(__DIR__, ".work")
parser = OptionParser.new do |options|
  options.banner = "Usage: run AWSM EMBEDDER [options], where EMBEDDER is built from embedder.cr"
  options.on("--filter TEXT", "only programs whose name contains this") { |text| filter = text }
  options.on("--timeout SECONDS", "for each program (30)") { |seconds| timeout = seconds.to_f.seconds }
  options.on("--work DIRECTORY", "where the programs are compiled and run") { |directory| work = directory }
  options.on("-j N", "programs at a time") { |number| jobs = number.to_i }
end
parser.parse
Driver.fail(parser.to_s) unless ARGV.size == 2
cli, embedder = ARGV.map { |path| File.realpath(path) }
wasm_tools = Driver.tool("WASM_TOOLS", "wasm-tools")

names = [] of String
programs = Driver.locked(work) do |place|
  guests = Guests.new(place)
  stale = {Cases::ALL, Cases::DIFFERENT, Cases::EXCLUDED}.flat_map(&.keys).reject { |name| guests.names.includes?(name) }
  Driver.fail("there are no programs #{stale.join(", ")}") unless stale.empty?
  names = guests.names.reject { |name| Cases::EXCLUDED.has_key?(name) || !name.includes?(filter) }.sort!
  Driver.fail("no program is called #{filter}") if names.empty?
  companions = names.flat_map { |name| Cases::ALL[name]?.try(&.companions) || [] of String }
  guests.build((names + companions).uniq.sort!, wasm_tools)
end

space = Workspace.create(work)
errors = Driver.map(names, jobs) do |name|
  check(Setting.new(cli, embedder, programs, name, File.join(space, name), timeout))
end
names.zip(errors) { |name, error| puts "FAIL #{name}\n     #{error.strip[0, 4000].gsub('\n', "\n     ")}" if error }
different = names.count { |name| Cases::DIFFERENT.has_key?(name) }
puts "#{errors.count(&.nil?)}/#{names.size} programs behave as expected, #{different} of them differently than in wasmtime"
exit 1 unless errors.all?(&.nil?)
