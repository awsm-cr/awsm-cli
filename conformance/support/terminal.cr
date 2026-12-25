lib LibC
  fun posix_openpt(flags : Int) : Int
  fun grantpt(descriptor : Int) : Int
  fun unlockpt(descriptor : Int) : Int
  fun ptsname(descriptor : Int) : Char*
end

module Terminal
  extend self

  # Runs a command with a new terminal for its standard streams. Returns nil if it takes
  # too long.
  def run(command : Array(String), timeout : Time::Span) : Process::Status?
    terminal, name = open
    process = File.open(name, "r+") do |file|
      Process.new(command.first, command.skip(1), input: file, output: file, error: file)
    end
    ended = Channel(Process::Status).new(1)
    spawn { ended.send(process.wait) }
    select
    when status = ended.receive
      status
    when timeout(timeout)
      process.signal(:kill) unless process.terminated?
      ended.receive
      nil
    end
  ensure
    terminal.try(&.close)
  end

  # Creates a terminal. Returns its near end, and the name of the one for programs.
  private def open : {IO::FileDescriptor, String}
    descriptor = LibC.posix_openpt(LibC::O_RDWR)
    raise IO::Error.from_errno("posix_openpt") if descriptor < 0
    terminal = IO::FileDescriptor.new(descriptor)
    raise IO::Error.from_errno("grantpt") if LibC.grantpt(descriptor) != 0 || LibC.unlockpt(descriptor) != 0
    {terminal, String.new(LibC.ptsname(descriptor))}
  end
end
