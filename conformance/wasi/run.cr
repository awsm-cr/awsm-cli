# Runs the official WASI testsuite against awsm. Every test must pass.
#
#     shards build --release
#     crystal run conformance/wasi/run.cr -- bin/awsm
#
# Uses the prebuilt programs of WebAssembly/wasi-testsuite, pinned in `SUITE`. Only its
# data is used; none of its scripts run. Every test runs in its own process on a private
# copy of its fixture directory.
require "awsm-ast/conformance/driver"
require "file_utils"
require "../support/workspace"
require "./script"

SUITE = {"WebAssembly/wasi-testsuite", "de056c60895ff589996da758c91200cda41feebe"}

filter, timeout, jobs, work = "", 20.seconds, System.cpu_count.to_i, File.join(__DIR__, ".work")
parser = OptionParser.new do |options|
  options.banner = "Usage: run AWSM [options]"
  options.on("--filter TEXT", "only tests whose name contains this") { |text| filter = text }
  options.on("--timeout SECONDS", "for each step of a test (20)") { |seconds| timeout = seconds.to_f.seconds }
  options.on("--work DIRECTORY", "where the testsuite and the copies go") { |directory| work = directory }
  options.on("-j N", "tests at a time") { |number| jobs = number.to_i }
end
parser.parse
cli = File.expand_path(ARGV[0]? || Driver.fail(parser.to_s))

# Most tests only expect exit code 0, so refuse a program that reports success without
# running anything.
control = Driver.run(cli, ["run", File.join(__DIR__, "no-such-file.wasm")], timeout: timeout)
if control.status.nil? || control.success? || control.error.empty?
  Driver.fail("#{cli} does not report failure for a missing module; is it the awsm executable?")
end

suite = Driver.locked(work) { |place| Driver.checkout(place, *SUITE) }
tests = Dir.glob(File.join(suite, "tests", "*", "testsuite", "*", "*.wasm")).to_h do |path|
  language, _, target, name = Path[path].relative_to(File.join(suite, "tests")).parts
  {"#{target}/#{language}/#{name.rchop(".wasm")}", path}
end
Driver.fail("testsuite is incomplete") if tests.size < 100
chosen = tests.select { |name, _| name.includes?(filter) }.to_a.sort
Driver.fail("no test is called #{filter}") if chosen.empty?
space = Workspace.create(work)
errors = Driver.map(chosen, jobs) do |name, path|
  Script.new(cli, path, File.join(space, name.gsub('/', '-')), timeout).run
end

total, failed = Hash(String, Int32).new(0), Hash(String, Int32).new(0)
chosen.zip(errors) do |(name, _), error|
  group = name.rpartition('/')[0]
  total[group] += 1
  next unless error
  failed[group] += 1
  puts "FAIL #{name}\n     #{error.strip.gsub('\n', "\n     ")}"
end
total.each { |group, count| puts "%-32s%4d/%d" % {group, count - failed[group], count} }
puts "%-32s%4d/%d" % {"TOTAL", total.values.sum - failed.values.sum, total.values.sum}
exit 1 unless failed.empty?
