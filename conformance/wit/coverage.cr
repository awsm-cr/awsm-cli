# Checks that every function and resource of the official WASI packages has an
# implementation that components are linked with, and that awsm calls every function
# that their worlds export.
#
#   crystal run conformance/wit/coverage.cr -- WASI_CHECKOUT...
#
# The checkouts are of https://github.com/WebAssembly/WASI; the CI workflow has the
# commits of the versions that awsm implements.
require "awsm"
require "awsm-wit"

module Coverage
  # The functions that awsm calls in components. The specs of awsm-cli and
  # awsm-wasi-http, and the WASI testsuite, check that it does.
  CALLED = {
    "wasi:cli/run"               => ["run"],
    "wasi:http/incoming-handler" => ["handle"],
    "wasi:http/handler"          => ["handle"],
    "wasi:http/filter-handler"   => ["handle-request", "handle-response"],
  }

  # The interfaces that the worlds of a package export.
  def self.exported(package : Awsm::Component::WIT::Package) : Array(Awsm::Component::WIT::Interface)
    package.worlds.values.flat_map do |world|
      world.exports.map do |name, item|
        raise "#{world.name} exports #{name}, which is no interface" unless item.is_a?(Awsm::Component::WIT::InterfaceItem)
        item.interface
      end
    end
  end

  # The interfaces that a world of the package imports, or that no world mentions.
  def self.imported(package : Awsm::Component::WIT::Package) : Array(Awsm::Component::WIT::Interface)
    imports = package.worlds.values.flat_map(&.imports.values).compact_map(&.as?(Awsm::Component::WIT::InterfaceItem).try(&.interface.id))
    only_exported = exported(package).map(&.id) - imports
    package.interfaces.values.reject(&.id.in?(only_exported))
  end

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
    Coverage.exported(resolution.root).each do |interface|
      id = interface.id.not_nil!
      names = interface.functions.keys
      checked += names.size
      failures.concat((names - Coverage::CALLED.fetch(id.partition('@').first, [] of String)).map { |name| "call of #{id}##{name}" })
    end
    Coverage.imported(resolution.root).each do |interface|
      id = interface.id.not_nil!
      names = Coverage.names(interface)
      checked += names.size
      failures.concat(Coverage.missing(linker, id, names).map { |name| "#{id}##{name}" })
    end
  end
end
failures.each { |failure| puts "MISSING #{failure}" }
puts "#{checked - failures.size}/#{checked} functions and resources are implemented"
exit 1 unless failures.empty? && checked > 0
