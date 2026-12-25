require "../support/service"
require "../support/terminal"
require "../support/upstream"
require "../support/workspace"

# How a program runs: with these executables and in an empty directory of its own.
# *programs* has the paths of all that are compiled.
record Setting, cli : String, embedder : String, programs : Hash(String, String), name : String, root : String, timeout : Time::Span do
  def path : String
    programs[name]
  end

  # The same in a new directory below this one.
  def in(directory : String) : Setting
    copy_with(root: File.join(root, directory).tap { |path| Dir.mkdir(path) })
  end
end

# A way to run a program, and what wasmtime's tests demand of it.
abstract class Program
  # Raises `Failed` unless the program does it.
  abstract def check(setting : Setting) : Nil

  # Others that have to be compiled for it.
  def companions : Array(String)
    [] of String
  end
end

# A program that `awsm run` runs.
class Case < Program
  TRAPPED    = 134
  ERRNO_MODE = {{ flag?(:darwin) ? "ERRNO_MODE_MACOS" : "ERRNO_MODE_UNIX" }}

  # *output* is all that it prints, if that matters, and *errors* a part of what it
  # reports. *mount* is what it knows its directory as. *prepare* gets the directory of
  # the setting, and returns more options. *file* is what the program's own file is
  # called. With *errno_mode*, it is told which error codes the system has.
  def initialize(@arguments : Array(String) = ["."], *, @options : Array(String) = [] of String,
                 @environment : Hash(String, String) = {} of String => String, @input : Bytes = Bytes.empty,
                 @code : Int32 = 0, @output : Bytes? = nil, @errors : String = "", @server : (-> Upstream)? = nil,
                 @network : Bool = true, @errno_mode : Bool = true, @file : String? = nil, @mount : String? = ".",
                 @prepare : (String -> Array(String))? = nil, @verify : (String ->)? = nil)
  end

  def check(setting : Setting) : Nil
    server = @server.try(&.call)
    begin
      check_result(run(setting, command(setting, server)))
    ensure
      server.try(&.close)
    end
    @verify.try(&.call(setting.root))
    server.try &.heads.each { |head| expect(!head.inspect.includes?("/victim"), "the invalid request was sent") }
  end

  protected def run(setting : Setting, command : Array(String)) : Guest
    Guest.run(command, setting.timeout, @input)
  end

  private def check_result(guest : Guest) : Nil
    expect(guest.code == @code, "exit code #{guest.code || "none"}, not #{@code}\n#{guest}")
    expect(@output.nil? || guest.output.bytes == @output, "unexpected output\n#{guest}")
    expect(String.new(guest.errors.bytes).includes?(@errors), "#{@errors.inspect} is not reported\n#{guest}")
  end

  private def command(setting : Setting, server : Upstream?) : Array(String)
    scratch, path = File.join(setting.root, "scratch"), setting.path
    Dir.mkdir(scratch)
    if file = @file
      path = File.join(setting.root, file)
      Workspace.copy(setting.path, path)
    end
    environment = @environment.dup
    environment[ERRNO_MODE] = "1" if @errno_mode
    server.try { |server| environment["HTTP_SERVER"] = server.address }
    options = environment.map { |name, value| "--env=#{name}=#{value}" }
    @mount.try { |mount| options.push("--dir", "#{scratch}::#{mount}") }
    options.concat(@options)
    @prepare.try { |prepare| options.concat(prepare.call(setting.root)) }
    options.push("--allow-network", "--allow-http", "--allow-private-network") if @network
    [setting.cli, "run"] + options + [path] + @arguments
  end
end

# A program whose streams the block uses while it runs.
class Talk < Case
  def initialize(errors : String = "", &@talk : Guest ->)
    super(errors: errors)
  end

  protected def run(setting : Setting, command : Array(String)) : Guest
    guest = Guest.new(command, setting.timeout)
    begin
      @talk.call(guest)
      guest.wait
      guest
    ensure
      guest.kill
    end
  end
end

# A program that has a directory for its standard input.
class DirectoryAsInput < Case
  protected def run(setting : Setting, command : Array(String)) : Guest
    guest = File.open(setting.root) { |directory| Guest.new(command, setting.timeout, directory) }
    begin
      guest.wait
      guest
    ensure
      guest.kill
    end
  end
end

# A program that has a terminal for its standard streams.
class OnTerminal < Case
  def check(setting : Setting) : Nil
    status = Terminal.run(command(setting, nil), setting.timeout)
    expect(status, "timed out")
    expect(status.try(&.success?), "ended with #{status}")
  end
end

# A program that runs in several ways.
class Variants < Program
  def initialize(@cases : Hash(String, Case))
  end

  def check(setting : Setting) : Nil
    @cases.each do |name, program|
      program.check(setting.in(name))
    rescue failure : Failed
      raise Failed.new("#{name}: #{failure.message}")
    end
  end
end

# A program that `awsm serve` runs, what to ask it, and what it must have printed in the
# end. In *options*, `{root}` is the directory of the setting.
class Serve < Program
  alias Ask = Proc(Service, String, Nil)

  def initialize(@ask : Ask, @options : Array(String) = [] of String, *, @server : (-> Upstream)? = nil,
                 @printed : (Guest ->)? = nil, @prepare : (String ->)? = nil)
  end

  def check(setting : Setting) : Nil
    server = @server.try(&.call)
    @prepare.try(&.call(setting.root))
    options = @options.map(&.gsub("{root}", setting.root))
    options.push("--allow-http", "--allow-private-network") if server
    Service.run(setting.cli, options << setting.path, setting.timeout) do |service|
      @ask.call(service, server.try(&.address) || "")
      guest = service.stop
      @printed.try(&.call(guest))
    end
  ensure
    server.try(&.close)
  end
end

# A program that needs more of a host than `awsm run` and `awsm serve` offer, with other
# programs that it is composed with. See embedder.cr.
class Embedded < Program
  getter companions : Array(String)

  def initialize(@companions : Array(String) = [] of String)
  end

  def check(setting : Setting) : Nil
    components = ([setting.name] + companions).map { |name| setting.programs[name] }
    guest = Guest.run([setting.embedder, setting.name, setting.root] + components, setting.timeout)
    expect(guest.code == 0, "exit code #{guest.code || "none"}\n#{guest}")
  end
end
