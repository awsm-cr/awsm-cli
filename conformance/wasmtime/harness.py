"""Runs awsm and the servers that its guests talk to."""
import contextlib
import http.client
import http.server
import signal
import socket
import subprocess
import threading
import time


class Failed(Exception):
    pass


def expect(condition, message):
    if not condition:
        raise Failed(message)


def finish(process, timeout, stdin=None):
    """Waits for the process and returns its output."""
    try:
        return process.communicate(stdin, timeout)
    except subprocess.TimeoutExpired:
        process.kill()
        output, errors = process.communicate()
        raise Failed(f"timed out after {timeout} s\n{describe(output, errors)}")


def describe(output, errors):
    return "\n".join(text.decode(errors="replace")[-60_000:] for text in (output, errors) if text)


def start(command, **options):
    return subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, **options)


class Echo(http.server.BaseHTTPRequestHandler):
    """Answers with the request's content, method and target. `/echo` answers
    before the content arrives."""
    protocol_version = "HTTP/1.1"

    def handle_any(self):
        self.close_connection = True
        if self.path == "/echo" and self.headers.get("Transfer-Encoding") == "chunked":
            return self.stream()
        length = self.headers.get("Content-Length")
        body = self.rfile.read(int(length)) if length else self.read_chunks()
        self.send_response(200)
        self.send_header("x-wasmtime-test-method", self.command)
        self.send_header("x-wasmtime-test-uri", self.path)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def stream(self):
        self.send_response(200)
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        for chunk in self.chunks():
            self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
        self.wfile.write(b"0\r\n\r\n")

    def read_chunks(self):
        return b"".join(self.chunks()) if self.headers.get("Transfer-Encoding") == "chunked" else b""

    def chunks(self):
        while size := int(self.rfile.readline(), 16):
            yield self.rfile.read(size)
            self.rfile.readline()
        while self.rfile.readline().strip():
            pass

    def __getattr__(self, name):
        if name.startswith("do_"):
            return self.handle_any
        raise AttributeError(name)

    def log_message(self, *_):
        pass


@contextlib.contextmanager
def echo_server():
    class Server(http.server.ThreadingHTTPServer):
        def handle_error(self, *_):
            pass  # Some guests hang up early.

    server = Server(("127.0.0.1", 0), Echo)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        yield "%s:%d" % server.server_address, []
    finally:
        server.shutdown()
        server.server_close()


@contextlib.contextmanager
def raw_server(*parts):
    """Answers every connection with fixed bytes once it received a request's
    head. Numbers among the parts are pauses in seconds. Yields the address and
    a list that the received heads are put on."""
    heads = []

    def serve(connection):
        with connection, contextlib.suppress(OSError):
            head = b""
            while b"\r\n\r\n" not in head and (data := connection.recv(65536)):
                head += data
            if not head:
                return
            heads.append(head)
            for part in parts:
                time.sleep(part) if isinstance(part, (int, float)) else connection.sendall(part)
            # Closing at once would break the connection of a client that is still
            # sending the content of its request.
            connection.shutdown(socket.SHUT_WR)
            connection.settimeout(5)
            while connection.recv(65536):
                pass

    def accept():
        with contextlib.suppress(OSError):
            while True:
                threading.Thread(target=serve, args=(listener.accept()[0],), daemon=True).start()

    with socket.create_server(("127.0.0.1", 0)) as listener:
        threading.Thread(target=accept, daemon=True).start()
        yield "%s:%d" % listener.getsockname(), heads


# What an HTTP/2 server says to someone who speaks HTTP/1.1.
def http2_server():
    return raw_server(b"\0\0\0\x04\0\0\0\0\0", b"\0\0\x08\x07\0\0\0\0\0\0\0\0\0\0\0\0\x01")


class Service:
    """An `awsm serve` process."""

    def __init__(self, cli, module, options, timeout):
        self.timeout = timeout
        self.process = start([cli, "serve", "--addr", "127.0.0.1:0", *options, str(module)], stdin=subprocess.DEVNULL)
        line = self.process.stderr.readline().decode()
        if "http://" not in line:
            output, errors = finish(self.process, 5)
            raise Failed(f"did not start serving: {line}{describe(output, errors)}")
        host, port = line.split("http://")[1].split("/")[0].rsplit(":", 1)
        self.address = (host, int(port))

    def request(self, method="GET", path="/", headers=(), body=None):
        """Sends a request and returns the response with its content. The Host
        header is `localhost` unless given."""
        connection = http.client.HTTPConnection(*self.address, timeout=self.timeout)
        try:
            connection.putrequest(method, path, skip_host=True, skip_accept_encoding=True)
            names = [name.lower() for name, _ in headers]
            for name, value in [*([] if "host" in names else [("Host", "localhost")]), *headers]:
                connection.putheader(name, value)
            if body is not None:
                connection.putheader("Content-Length", str(len(body)))
            connection.endheaders(body)
            response = connection.getresponse()
            try:
                response.content = response.read()
            except http.client.IncompleteRead as error:
                response.content = error.partial
                response.cut_short = True
            return response
        except (OSError, http.client.HTTPException) as error:
            raise Failed(f"{method} {path}: {error!r}")
        finally:
            connection.close()

    def raw(self, data):
        with socket.create_connection(self.address, self.timeout) as connection:
            connection.sendall(data)
            received = b""
            while data := connection.recv(65536):
                received += data
            return received

    def stop(self):
        """Interrupts the process and returns its output."""
        self.process.send_signal(signal.SIGINT)
        output, errors = finish(self.process, self.timeout)
        expect(self.process.returncode == 0, f"exit code {self.process.returncode}\n{describe(output, errors)}")
        return output, errors

    def kill(self):
        if self.process.poll() is None:
            self.process.kill()
            return describe(*self.process.communicate())
        return ""
