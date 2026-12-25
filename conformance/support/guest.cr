require "awsm-ast/conformance/driver"

# Awsm, or a guest that it runs, does something else than it should.
class Failed < Exception
end

def expect(condition, message : String) : Nil
  raise Failed.new(message) unless condition
end

# A process whose streams a test uses while it runs. Nothing here waits for longer than
# the timeout, and all that the process prints is read, so that it never gets stuck.
class Guest
  # How much of the output is shown of a guest that failed.
  SHOWN = 60_000

  # What a process has printed to one of its streams so far.
  class Output
    # All of it that was not taken yet.
    getter bytes = Bytes.empty
    @ended = false
    @changed = Channel(Nil).new(1)

    def initialize(@name : String, @io : IO, @timeout : Time::Span)
      spawn do
        buffer = Bytes.new(65536)
        while (size = @io.read(buffer)) > 0
          @bytes += buffer[0, size]
          notify
        end
      rescue IO::Error
        # `hang_up` closed it.
      ensure
        @ended = true
        notify
      end
    end

    # The next *size* bytes. Fewer if the stream ends before.
    def take(size : Int32) : Bytes
      wait { @bytes.size >= size }
      drop(size)
    end

    # The next line without its end, or nil at the end of the stream.
    def line : String?
      wait { @bytes.includes?(10_u8) }
      return if @bytes.empty?
      String.new(drop((@bytes.index(10_u8) || @bytes.size) + 1)).chomp
    end

    # Whatever is there, but something, unless the stream ends.
    def some : Bytes
      wait { !@bytes.empty? }
      drop(@bytes.size)
    end

    # Waits for the end of the stream.
    def finish(timeout : Time::Span = @timeout) : Nil
      wait(timeout) { false }
    end

    def hang_up : Nil
      @io.close
    end

    private def drop(size : Int32) : Bytes
      size = {size, @bytes.size}.min
      dropped, @bytes = @bytes[0, size], @bytes[size..]
      dropped
    end

    private def wait(timeout : Time::Span = @timeout, &) : Nil
      deadline = Time.instant + timeout
      until yield || @ended
        select
        when @changed.receive
        when timeout({deadline - Time.instant, Time::Span.zero}.max)
          raise Failed.new("timed out reading #{@name}")
        end
      end
    end

    private def notify : Nil
      select
      when @changed.send(nil)
      else # It will look at everything anyway.
      end
    end
  end

  getter output : Output
  getter errors : Output
  @process : Process
  @ended = Channel(Process::Status).new(1)
  @status : Process::Status?
  @reaping = false

  # Runs a command to its end, and returns the guest.
  def self.run(command : Array(String), timeout : Time::Span, input : Bytes = Bytes.empty) : Guest
    guest = new(command, timeout)
    begin
      # On the side, because it may print before it reads everything.
      spawn { guest.write(input); guest.close_input }
      guest.wait(close_input: false)
      guest
    ensure
      guest.kill
    end
  end

  def initialize(command : Array(String), @timeout : Time::Span, input : Process::Stdio = Process::Redirect::Pipe)
    @process = Process.new(command.first, command.skip(1), input: input, output: Process::Redirect::Pipe, error: Process::Redirect::Pipe)
    @output = Output.new("stdout", @process.output, @timeout)
    @errors = Output.new("stderr", @process.error, @timeout)
  end

  # Writes to the standard input. It is no failure if nobody reads it.
  def write(bytes : Bytes) : Nil
    @process.input.write(bytes)
    @process.input.flush
  rescue IO::Error
  end

  def close_input : Nil
    @process.input?.try(&.close)
  rescue IO::Error
  end

  def signal(signal : Signal) : Nil
    @process.signal(signal)
  end

  # Waits until the process has ended. Returns its exit code, or nil if a signal ended it.
  def wait(*, close_input : Bool = true) : Int32?
    self.close_input if close_input
    deadline = Time.instant + @timeout
    begin
      {@output, @errors}.each(&.finish({deadline - Time.instant, Time::Span.zero}.max))
      reap({deadline - Time.instant, 1.second}.max) || raise Failed.new("")
    rescue Failed
      kill
      raise Failed.new("timed out after #{@timeout.total_seconds} s\n#{self}")
    end
    code
  end

  def code : Int32?
    @status.try(&.exit_code?)
  end

  # Ends the process if it still runs.
  def kill : Nil
    return if @status
    @process.signal(:kill) unless @process.terminated?
    {@output, @errors}.each do |stream|
      stream.finish(1.second)
    rescue Failed
      # Another process that it has started still holds the stream.
    end
    reap(@timeout)
  end

  # What is left of the output.
  def to_s(io : IO) : Nil
    {@output, @errors}.map(&.bytes).reject(&.empty?).join(io, '\n') { |bytes| io << String.new(bytes[-SHOWN..]? || bytes).scrub }
  end

  # `Process#wait` closes the pipes, so everything must have been read before.
  private def reap(timeout : Time::Span) : Process::Status?
    spawn { @ended.send(@process.wait) } unless @reaping
    @reaping = true
    select
    when status = @ended.receive then @status = status
    when timeout(timeout) then nil
    end
  end
end
