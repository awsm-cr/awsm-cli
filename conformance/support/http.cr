require "socket"

# As much of HTTP/1.1 as the tests need to talk to guests. It is small on purpose, and
# shares nothing with awsm: what is wrong there must not be wrong here, too. Messages that
# are cut short or malformed can be told from complete ones.
module HTTP1
  extend self

  alias Fields = Array({String, String})

  # The longest line of a head. Guests send targets that are longer than most servers allow.
  MAX_LINE = 1 << 20

  # The start line of a message, and its headers in their order.
  record Head, start : String, fields : Fields do
    # Values of a header, in one string like RFC 9110 has it.
    def []?(name : String) : String?
      values = all(name)
      values.join(", ") unless values.empty?
    end

    def all(name : String) : Array(String)
      fields.compact_map { |key, value| value if key.compare(name, case_insensitive: true) == 0 }
    end

    def chunked? : Bool
      self["Transfer-Encoding"]?.try(&.downcase.includes?("chunked")) || false
    end
  end

  # *complete?* is false if the connection ended before the body did.
  record Body, content : Bytes, trailers : Fields = Fields.new, complete : Bool = true

  record Response, status : Int32, head : Head, body : Body do
    def []?(name : String) : String?
      head[name]?
    end

    def content : Bytes
      body.content
    end

    def text : String
      String.new(content)
    end

    def cut_short? : Bool
      !body.complete
    end
  end

  # Reads the head of a message. Nil if the connection ends before one starts.
  def read_head(io : IO) : Head?
    start = io.gets(MAX_LINE, chomp: true) || return
    Head.new(start, read_fields(io))
  end

  # Yields the chunks of a body. Returns its trailers.
  def each_chunk(io : IO, & : Bytes ->) : Fields
    until (size = line(io).partition(';')[0].strip.to_i(16)) == 0
      chunk = Bytes.new(size)
      io.read_fully(chunk)
      line(io)
      yield chunk
    end
    read_fields(io)
  end

  # Reads the body that belongs to *head*. If that has no length, there is none, or
  # everything is part of it *to_end*.
  def read_body(io : IO, head : Head, *, to_end : Bool) : Body
    content = IO::Memory.new
    if head.chunked?
      trailers = each_chunk(io) { |chunk| content.write(chunk) }
      return Body.new(content.to_slice, trailers)
    elsif length = head["Content-Length"]?
      return Body.new(content.to_slice, complete: false) if IO.copy(io, content, length.to_i64) < length.to_i64
    elsif to_end
      IO.copy(io, content)
    end
    Body.new(content.to_slice)
  rescue IO::EOFError
    Body.new(content.try(&.to_slice) || Bytes.empty, complete: false)
  end

  def write_head(io : IO, start : String, fields : Fields) : Nil
    io << start << "\r\n"
    fields.each { |name, value| io << name << ": " << value << "\r\n" }
    io << "\r\n"
  end

  def write_chunk(io : IO, chunk : Bytes) : Nil
    io << chunk.size.to_s(16) << "\r\n"
    io.write(chunk)
    io << "\r\n"
  end

  # Ends a body in chunks.
  def write_trailers(io : IO, trailers : Fields = Fields.new) : Nil
    write_head(io, "0", trailers)
  end

  # Sends a request, and returns the response. The Host header is `localhost` unless given.
  def request(address : Socket::IPAddress, timeout : Time::Span, method : String, target : String,
              fields : Fields, content : Bytes?) : Response
    connect(address, timeout) do |socket|
      fields = [{"Host", "localhost"}] + fields unless fields.any? { |name, _| name.downcase == "host" }
      fields += [{"Content-Length", content.size.to_s}] if content
      write_head(socket, "#{method} #{target} HTTP/1.1", fields)
      content.try { |bytes| socket.write(bytes) }
      socket.flush
      loop do
        head = read_head(socket) || raise Failed.new("#{method} #{target}: no response")
        status = head.start.match(/\AHTTP\/1\.[01] (\d{3})( |\z)/).try(&.[1].to_i) || raise Failed.new("#{method} #{target}: malformed response #{head.start.inspect}")
        next if status < 200
        empty = method == "HEAD" || status.in?(204, 304)
        return Response.new(status, head, empty ? Body.new(Bytes.empty) : read_body(socket, head, to_end: true))
      end
    end
  rescue error : IO::Error | ArgumentError
    raise Failed.new("#{method} #{target}: #{error.message}")
  end

  # Connects for as long as the block runs. Nothing takes longer than the timeout.
  def connect(address : Socket::IPAddress, timeout : Time::Span, &)
    socket = TCPSocket.new(address.address, address.port, connect_timeout: timeout)
    begin
      socket.read_timeout = socket.write_timeout = timeout
      socket.sync = false
      yield socket
    ensure
      socket.close rescue nil
    end
  end

  private def line(io : IO) : String
    io.gets(MAX_LINE, chomp: true) || raise IO::EOFError.new
  end

  private def read_fields(io : IO) : Fields
    fields = Fields.new
    until (field = line(io)).empty?
      name, _, value = field.partition(':')
      fields << {name.strip, value.strip}
    end
    fields
  end
end
