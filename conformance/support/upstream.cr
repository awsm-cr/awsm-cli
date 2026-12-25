require "./http"

# A server on a port of its own that guests talk to. Every connection is for one request.
class Upstream
  # What the server got from a guest, which it answers through this.
  class Exchange
    getter head : HTTP1::Head
    getter method : String
    getter target : String

    def initialize(@io : IO, @head)
      @method, _, rest = @head.start.partition(' ')
      @target = rest.partition(' ')[0]
    end

    def body : HTTP1::Body
      HTTP1.read_body(@io, @head, to_end: false)
    end

    def respond(status : Int32, fields : HTTP1::Fields, content : Bytes) : Nil
      start(status, fields + [{"Content-Length", content.size.to_s}])
      @io.write(content) unless @method == "HEAD"
    end

    def respond(status : Int32, fields : HTTP1::Fields, chunks : Enumerable(String), trailers : HTTP1::Fields) : Nil
      fields += [{"Transfer-Encoding", "chunked"}]
      fields += [{"Trailer", trailers.join(", ", &.[0])}] unless trailers.empty?
      start(status, fields)
      chunks.each { |chunk| HTTP1.write_chunk(@io, chunk.to_slice) }
      HTTP1.write_trailers(@io, trailers)
    end

    # Sends every chunk of the request back when it arrives. The response starts before.
    def echo : Nil
      start(200, [{"Transfer-Encoding", "chunked"}])
      @io.flush
      HTTP1.each_chunk(@io) do |chunk|
        HTTP1.write_chunk(@io, chunk)
        @io.flush
      end
      HTTP1.write_trailers(@io)
    end

    # Sends bytes as they are.
    def raw(bytes : Bytes) : Nil
      @io.write(bytes)
      @io.flush
    end

    private def start(status : Int32, fields : HTTP1::Fields) : Nil
      HTTP1.write_head(@io, "HTTP/1.1 #{status} Some reason", fields)
    end
  end

  # Heads of the requests so far.
  getter heads = [] of HTTP1::Head

  def initialize(&@answer : Exchange ->)
    @server = TCPServer.new("127.0.0.1", 0)
    spawn do
      while socket = @server.accept?
        spawn serve(socket)
      end
    end
  end

  # Host and port.
  def address : String
    @server.local_address.to_s
  end

  def close : Nil
    @server.close
  end

  # Answers with the request's content, method and target. `/echo` answers before the
  # content arrives.
  def self.echo : Upstream
    new do |exchange|
      next exchange.echo if exchange.target == "/echo" && exchange.head.chunked?
      content = exchange.body.content
      exchange.respond(200, [{"x-wasmtime-test-method", exchange.method}, {"x-wasmtime-test-uri", exchange.target}], content)
    end
  end

  # Answers every request with fixed bytes once its head is there, and pauses in between.
  def self.raw(*parts : Bytes | String | Time::Span) : Upstream
    new do |exchange|
      parts.each { |part| part.is_a?(Time::Span) ? sleep(part) : exchange.raw(part.to_slice) }
    end
  end

  # Says what an HTTP/2 server does to someone who speaks HTTP/1.1.
  def self.http2 : Upstream
    raw(Bytes[0, 0, 0, 4, 0, 0, 0, 0, 0], Bytes[0, 0, 8, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
  end

  private def serve(socket : TCPSocket) : Nil
    socket.sync = false
    socket.read_timeout = socket.write_timeout = 1.minute
    head = HTTP1.read_head(socket) || return
    @heads << head
    @answer.call(Exchange.new(socket, head))
    socket.flush
    # Closing at once would break the connection of a client that is still sending the
    # content of its request.
    socket.close_write
    socket.read_timeout = 5.seconds
    socket.skip_to_end
  rescue IO::Error | ArgumentError
    # Some guests hang up early or send nonsense. They notice what they get.
  ensure
    socket.close rescue nil
  end
end
