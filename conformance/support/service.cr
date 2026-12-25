require "./guest"
require "./http"

# A guest that `awsm serve` runs.
class Service
  getter address : Socket::IPAddress

  # Starts to serve, and closes it after the block. What goes wrong is reported together
  # with what the guest has printed.
  def self.run(cli : String, options : Array(String), timeout : Time::Span, & : Service -> T) : T forall T
    service = new(Guest.new([cli, "serve", "--addr", "127.0.0.1:0"] + options, timeout, Process::Redirect::Close), timeout)
    begin
      yield service
    rescue failure : Failed
      service.guest.kill
      raise Failed.new("#{failure.message}\n#{service.guest}")
    ensure
      service.guest.kill
    end
  end

  getter guest : Guest

  def initialize(@guest : Guest, @timeout : Time::Span)
    @address = begin
      Service.address(@guest)
    rescue failure : Failed
      @guest.kill
      raise failure
    end
  end

  # Where a guest listens, which awsm reports in the first line that has a URL.
  def self.address(guest : Guest) : Socket::IPAddress
    seen = [] of String
    while line = guest.errors.line
      if found = line.match(/http:\/\/([\d.]+):(\d+)/)
        return Socket::IPAddress.new(found[1], found[2].to_i)
      end
      seen << line
    end
    guest.wait
    raise Failed.new("did not start serving: #{seen.join('\n')}\n#{guest}")
  end

  def request(method : String = "GET", target : String = "/", fields : HTTP1::Fields = HTTP1::Fields.new,
              content : Bytes? = nil) : HTTP1::Response
    HTTP1.request(@address, @timeout, method, target, fields, content)
  end

  # Sends bytes as they are, and returns everything that comes back.
  def raw(bytes : Bytes) : String
    HTTP1.connect(@address, @timeout) do |socket|
      socket.write(bytes)
      socket.flush
      socket.gets_to_end
    end
  rescue error : IO::Error
    raise Failed.new("#{String.new(bytes[0, {bytes.size, 100}.min]).inspect}: #{error.message}")
  end

  # Interrupts the process. It has to end without an error.
  def stop : Guest
    @guest.signal(:int)
    code = @guest.wait
    expect(code == 0, "exit code #{code}")
    @guest
  end
end
