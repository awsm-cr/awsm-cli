# Checks that every function and resource of the official WASI packages has an
# implementation that components are linked with.
#
#   crystal run conformance/wit/coverage.cr -- WASI_CHECKOUT...
#
# The checkouts are of https://github.com/WebAssembly/WASI; the CI workflow has the
# commits of the versions that awsm implements.
require "awsm"
require "awsm-wit"

module Coverage
  # Interfaces that components export and the host calls, rather than the other
  # way around. The specs of awsm-cli and the WASI testsuite exercise the first
  # two. `filter-handler` is an unstable feature that awsm does not have.
  EXPORTS = {"wasi:cli/run", "wasi:http/incoming-handler", "wasi:http/filter-handler"}

  # The names a guest can import from an interface: its functions, and the
  # resources it defines or uses.
  def self.names(interface : Awsm::Component::WIT::Interface) : Array(String)
    interface.functions.keys + interface.types.select { |_, type| type.resource? }.keys
  end

  # The names of an interface that *linker* lacks.
  def self.missing(linker : Awsm::Component::Linker, id : String, names : Array(String)) : Array(String)
    definition = linker.find(id).as?(Awsm::Component::Linker::Interface)
    definition ? names - definition.items.keys : names
  end
end

linker = Awsm::Engine.new.component_linker
checked = 0
failures = [] of String
ARGV.each do |checkout|
  packages = Dir.glob(File.join(checkout, "proposals/*/wit")).sort!
  abort "#{checkout} has no WIT packages" if packages.empty?
  packages.each do |package|
    others = packages.reject(package)
    resolution = Awsm::Component::WIT.load(package, others, features: nil)
    resolution.root.interfaces.each_value do |interface|
      id = interface.id.not_nil!
      next if id.partition('@').first.in?(Coverage::EXPORTS)
      names = Coverage.names(interface)
      checked += names.size
      failures.concat(Coverage.missing(linker, id, names).map { |name| "#{id}##{name}" })
    end
  end
end
failures.each { |failure| puts "MISSING #{failure}" }
puts "#{checked - failures.size}/#{checked} functions and resources are implemented"
exit 1 unless failures.empty? && checked > 0
