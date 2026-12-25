"""How wasmtime's tests run its guest programs, and what they demand of them.

Follows crates/wasi/tests, crates/wasi-http/tests and tests/all/cli_tests.rs of
wasmtime. Programs that are not mentioned run with the defaults of `Case`.
"""
import base64
import contextlib
import dataclasses
import hashlib
import os
import pty
import shutil
import subprocess
import sys

from harness import Failed, Service, describe, echo_server, expect, finish, http2_server, raw_server, start

TRAPPED = 134
ERRNO_MODE = "ERRNO_MODE_MACOS" if sys.platform == "darwin" else "ERRNO_MODE_UNIX"
VERSE = b"So rested he by the Tumtum tree"
RESOURCES = b"too many"
EXCESS = b"permitted"

# Programs that need something awsm does not implement.
EXCLUDED = dict.fromkeys(["p2_tls_sample_application", "p3_tls_sample_application"],
                         "wasi:tls is a proposal at version 0.2.0-draft and 0.3.0-draft, and no part of any release of WASI")

# Programs that demand something else of wasmtime than WASI does of a host, with
# the reason why awsm differs, and what is reported because of that. The quotes
# are from WASI's WIT files.
DIFFERENT = {
    # `check-write`: "Returns the number of bytes permitted for the next call to `write`." Nothing demands that this is 0
    # after a write, and awsm's writes to files are done when they return.
    "p2_empty_write": ("a write to a file is done at once, so there is never a pending one to wait for", b"src/bin/p2_empty_write.rs:23"),
    # `last-operation-failed`: "After this, the stream will be closed. All future operations return `stream-error::closed`."
    "p2_http_outbound_request_content_length_excess": ("a stream is closed after it failed; wasmtime repeats the failure", b"request closed"),
    # `file-integrity-sync`: "The precise semantics of this operation have not yet been defined for WASI. At this time, it
    # should be interpreted as a request, and not a requirement."
    "p2_path_filestat": ("awsm fulfils `file-integrity-sync`; the program wants it to be refused", b"FILE_INTEGRITY_SYNC not supported"),
    # `link-at` takes "Flags determining the method of how the path is resolved", which can only be `symlink-follow`. The
    # program wants that to be refused with `invalid`.
    "p2_path_link": ("awsm follows links in `link-at` if asked to", b"src/bin/p2_path_link.rs:178"),
    # `path-with-query`: "When `none`, this represents an empty Path and empty Query." Such a request is valid, and is for
    # `/` (RFC 9112, 3.2.1). WASI's test suite demands it, too: https://github.com/WebAssembly/WASI/issues/949
    **dict.fromkeys(["p2_http_outbound_request_missing_path_and_query", "p3_http_outbound_request_missing_path_and_query"],
                    ("a request without a path asks for `/`; the program wants it to fail", b"assertion failed: res.is_err()")),
    # `set-authority`: "Fails if the string given is not a syntactically valid URI authority." An authority can have
    # user information (RFC 3986, 3.2), and WASI's test suite sets one. awsm refuses to send it.
    **dict.fromkeys(["p2_http_outbound_request_response_build", "p3_http_outbound_request_response_build"],
                    ("`set-authority` accepts user information; the program wants it to be refused", b'Some("user@example.com")')),
    # `request.new`: "The returned future resolves to result of transmission of this request." The server gets the whole
    # request, which has no body, before it answers in HTTP/2; `client.send` reports that. The program for 0.2 checks it.
    "p3_http_outbound_request_invalid_version": ("what a server answers is no failure of the request's transmission", b"expected request transmission to fail: ()"),
    # "API's typically only return the errors documented per API combined with a couple of errors that are always possible:
    # - `unknown` - `access-denied`". The program wants `permanent-resolver-failure`, which is for EAI_FAIL.
    "p2_cli_no_ip_name_lookup": ("without a network, a lookup is reported as denied, not as a failure of the resolver", b'"access-denied"'),
    # The program polls for 10 000 events, and runs with an option of wasmtime that makes this ENOMEM. awsm's limits are
    # fixed, 4096 events here, and reported like those of a system: poll(2) fails with EINVAL.
    "p1_cli_hostcall_fuel": ("polling for too many events is invalid, not out of memory", b"src/bin/p1_cli_hostcall_fuel.rs:94"),
    # `connect`: "this function only changes the local socket configuration and does not generate any network traffic."
    # What a filter forbids is sending, and nothing gets to the forbidden address. The program also wants `invalid-state`
    # for sending without an address, where `send` has `invalid-argument`: "The socket is not "connected" and no value for
    # `remote-address` was provided."
    "p3_sockets_udp_send_race": ("connecting to a forbidden address works, only sending there is denied", b"src/bin/p3_sockets_udp_send_race.rs:26"),
}

# Of these, the ones that behave as in wasmtime if the timing is right. The server's
# answer may arrive while the guest is still ending its request, which then fails.
EITHER = {"p3_http_outbound_request_invalid_version"}


@dataclasses.dataclass
class Tools:
    """What the programs are run with, and the paths of the compiled programs."""
    cli: str
    embedder: str
    modules: dict


@dataclasses.dataclass
class Case:
    """A program that `awsm run` runs, in a directory of its own."""
    arguments: list = dataclasses.field(default_factory=lambda: ["."])
    options: list = dataclasses.field(default_factory=list)
    environment: dict = dataclasses.field(default_factory=dict)
    stdin: bytes = b""
    code: int = 0
    stdout: bytes | None = None
    stderr: bytes = b""  # is part of it
    server: object = None
    network: bool = True
    errno_mode: bool = True  # whether the program is told the system's error codes
    name: str | None = None  # of the program's file
    mount: str | None = "."  # what the program knows its directory as
    prepare: object = lambda root: []  # returns more options
    verify: object = lambda root: None

    def command(self, cli, module, root, address=None):
        scratch = root / "scratch"
        scratch.mkdir()
        environment = {**({ERRNO_MODE: "1"} if self.errno_mode else {}), **self.environment}
        if self.name:
            module = shutil.copy2(module, root / self.name)
        if address:
            environment["HTTP_SERVER"] = address
        options = [f"--env={name}={value}" for name, value in environment.items()]
        if self.mount:
            options += ["--dir", f"{scratch}::{self.mount}"]
        options += [*self.options, *self.prepare(root)]
        if self.network:
            options += ["--allow-network", "--allow-http", "--allow-private-network"]
        return [cli, "run", *options, str(module), *self.arguments]

    def check(self, tools, name, module, root, timeout):
        with self.server() if self.server else contextlib.nullcontext((None, [])) as (address, heads):
            process = start(self.command(tools.cli, module, root, address), stdin=subprocess.PIPE)
            output, errors = finish(process, timeout, self.stdin)
        shown = describe(output, errors)
        expect(process.returncode == self.code, f"exit code {process.returncode}, not {self.code}\n{shown}")
        expect(self.stdout is None or output == self.stdout, f"unexpected output\n{shown}")
        expect(self.stderr in errors, f"{self.stderr!r} is not reported\n{shown}")
        self.verify(root)
        for head in heads:
            expect(b"/victim" not in head, "the invalid request was sent")


@dataclasses.dataclass
class Variants:
    """A program that is run in several ways."""
    cases: list

    def check(self, tools, name, module, root, timeout):
        for index, case in enumerate(self.cases):
            directory = root / str(index)
            directory.mkdir()
            try:
                case.check(tools, name, module, directory, timeout)
            except Failed as failure:
                raise Failed(f"{case.arguments}: {failure}")


@dataclasses.dataclass
class Talk:
    """A program whose streams a function uses while it runs."""
    talk: object
    case: Case = dataclasses.field(default_factory=Case)

    def check(self, tools, name, module, root, timeout):
        process = start(self.case.command(tools.cli, module, root), stdin=subprocess.PIPE)
        try:
            self.talk(process)
            errors = process.stderr.read()
            code = process.wait(timeout)
            expect(code == 0, f"exit code {code}\n{describe(b'', errors)}")
            expect(self.case.stderr in errors, f"{self.case.stderr!r} is not reported\n{describe(b'', errors)}")
        except subprocess.TimeoutExpired:
            raise Failed("timed out")
        finally:
            process.kill()
            for stream in (process.stdin, process.stdout, process.stderr):
                with contextlib.suppress(OSError):
                    stream.close()
            process.wait()


@dataclasses.dataclass
class Serve:
    """A program that `awsm serve` runs, and what to ask it. The function may
    return more checks for when the server has stopped."""
    ask: object
    options: list = dataclasses.field(default_factory=list)
    server: object = None

    def check(self, tools, name, module, root, timeout):
        with self.server() if self.server else contextlib.nullcontext((None, [])) as (address, _):
            options = [option.format(root=root) for option in self.options]
            if address:
                options += ["--allow-http", "--allow-private-network"]
            service = Service(tools.cli, module, options, timeout)
            try:
                afterwards = self.ask(service, address) if address else self.ask(service)
                output, errors = service.stop()
            except Failed as failure:
                raise Failed(f"{failure}\n{service.kill()}")
            finally:
                service.kill()
            if afterwards:
                afterwards(output, errors)


@dataclasses.dataclass
class Embedded:
    """A program that needs more of a host than `awsm run` and `awsm serve`
    offer, with other programs that it is composed with. See embedder.cr."""
    companions: list = dataclasses.field(default_factory=list)

    def check(self, tools, name, module, root, timeout):
        components = [str(tools.modules[other]) for other in [name, *self.companions]]
        process = start([tools.embedder, name, str(root), *components], stdin=subprocess.DEVNULL)
        output, errors = finish(process, timeout)
        expect(process.returncode == 0, f"exit code {process.returncode}\n{describe(output, errors)}")


# Files and directories

def write(root, files, base="scratch"):
    for name, content in files.items():
        path = root / base / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
    return []


def files(**contents):
    return Case(mount="/", prepare=lambda root: write(root, {name.replace("_", "."): text for name, text in contents.items()}))


def read_only(contents={"test.txt": b"read only test file\n"}, guest="readonly", **options):
    def prepare(root):
        write(root, contents, "readonly")
        return ["--read-only-dir", f"{root}/readonly::{guest}"]

    def verify(root):
        found = {str(path.relative_to(root / "readonly")): path.read_bytes() for path in (root / "readonly").rglob("*") if path.is_file()}
        expect(found == contents, f"the read-only directory was changed: {found}")
    return Case(prepare=prepare, verify=verify, **options)


def sandbox():
    def prepare(root):
        (root / "sandbox").mkdir()
        write(root, {"secret": b"secret\n"}, "outside")
        return ["--dir", f"{root}/sandbox::sandbox"]

    def verify(root):
        expect((root / "outside/secret").exists(), "`outside` was moved out of place")
        expect(not (root / "sandbox/stolen").exists(), "`outside` was moved into the sandbox")
    return Case(prepare=prepare, verify=verify)


def appended(root):
    expect((root / "scratch/bar.txt").read_bytes() == POEM.replace(b"|", b"\n"), "wrong content")


def ancient(root):
    write(root, {"extreme.dat": b"hello"})
    for seconds in [-2**63 // 10**9, -2**31]:
        with contextlib.suppress(OSError, OverflowError):
            os.utime(root / "scratch/extreme.dat", (seconds, seconds))
            break
    return []


POEM = b"'Twas brillig, and the slithy toves.|Did gyre and gimble in the wabe;|All mimsy were the borogoves,|And the mome raths outgrabe.|"
LISTING = {name: b"" for name in ["foo.txt", "bar.txt", "baz.txt", "sub/wow.txt", "sub/yay.txt"]}


# Standard streams

def hang_up(process):
    process.stdout.read1(64)
    process.stdout.close()


def prompt(text, answer=b""):
    def talk(process):
        found = process.stdout.read1(10)
        expect(found == text, f"{found!r} was written before waiting for input")
        process.stdin.write(answer)
        process.stdin.close()
    return talk


class DirectoryAsStdin(Case):
    def check(self, tools, name, module, root, timeout):
        descriptor = os.open(root, os.O_RDONLY)
        try:
            process = start(self.command(tools.cli, module, root), stdin=descriptor)
        finally:
            os.close(descriptor)
        output, errors = finish(process, timeout)
        expect(process.returncode == 0 and self.stderr in errors, describe(output, errors))


class Terminal(Case):
    """Has a terminal for its standard streams."""

    def check(self, tools, name, module, root, timeout):
        terminal, descriptor = pty.openpty()
        try:
            process = subprocess.Popen(self.command(tools.cli, module, root), stdin=descriptor, stdout=descriptor, stderr=descriptor)
            try:
                code = process.wait(timeout)
            finally:
                process.kill()
                process.wait()
            expect(code == 0, f"exit code {code}")
        except subprocess.TimeoutExpired:
            raise Failed("timed out")
        finally:
            os.close(descriptor)
            os.close(terminal)


# HTTP

DUPLICATE_LENGTH = (b"HTTP/1.1 200 OK\r\ncontent-length: 5\r\ncontent-length: 100\r\ntransfer-encoding: chunked\r\n\r\n0\r\n\r\n",)
FIRST_CHUNK = b"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5\r\nfirst\r\n"
MEGABYTE = bytes(n * 251 % 256 for n in range(1, 2**20 + 1))


def answers(status=200, content=None, headers=()):
    def ask(service, *_):
        for _ in range(2):
            response = service.request(headers=headers)
            expect(response.status == status, f"status {response.status}")
            expect(content is None or response.content == content, f"content {response.content!r}")
    return ask


def answers_once(content):
    def ask(service):
        response = service.request()
        expect((response.status, response.content) == (200, content), f"{response.status} {response.content!r}")
    return ask


def echo_env(service):
    for name, value in [("FOO", "bar"), ("BAR", None)]:
        response = service.request(headers=[("env", name)])
        expect((response.status, response.getheader("env")) == (200, value), f"{name}: {response.status} {response.getheader('env')}")


def hosts(service):
    """RFC 9112, section 3.2"""
    answers(content=b"Hello, WASI!")(service)
    valid = ["localhost", "example.com:8080", "[::1]"]
    invalid = ["a.example\r\nHost: b.example", "\x80", "user@evil.com", "example.com:abc", "example.com:", "example.com:65536", ":8080"]
    requests = [(200, f"GET / HTTP/1.1\r\nHost: {host}\r\n\r\n") for host in valid]
    requests += [(400, f"GET / HTTP/1.1\r\nHost: {host}\r\n\r\n") for host in invalid]
    requests += [(400, "GET / HTTP/1.1\r\n\r\n"), (400, "GET http://localhost/ HTTP/1.1\r\n\r\n")]
    requests += [(200, "GET http://localhost/ HTTP/1.1\r\nHost: localhost\r\n\r\n")]
    requests += [(400, "GET http://user@localhost/ HTTP/1.1\r\nHost: localhost\r\n\r\n")]
    for status, request in requests:
        response = service.raw(request.encode("latin-1"))
        expect(response.startswith(b"HTTP/1.1 %d" % status), f"{request!r}: {response[:60]!r}")


def authority(service, target="http://localhost/"):
    answers()(service)
    response = service.raw(f"GET {target} HTTP/1.1\r\nHost: localhost\r\n\r\n".encode())
    expect(response.startswith(b"HTTP/1.1 200"), repr(response))


def trailers(service):
    head = b"POST / HTTP/1.1\r\nHost: a\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n"
    malformed = b"trailers=error-code=ErrorCode::HttpProtocolError"
    for rest, expected in [(b": v\r\n\r\n", malformed), (b"NoColonHere\r\n\r\n", malformed), (b"X-A: a\0b\r\n\r\n", malformed),
                           (b"0\r\n\r\n", malformed), (b"\r\n", b"trailers=none"), (b"X-A: b\r\n\r\n", b"trailers=field-count=1")]:
        response = service.raw(head + rest)
        expect(expected in response, f"{rest!r}: {response!r}")


def prints(service):
    answers()(service)

    def afterwards(output, errors):
        text = b"this is half a print to std%s\n\nafter empty\n"
        expect(output == 2 * (text % b"out"), f"unexpected output {output!r}")
        expect(errors.count(text % b"err" + b"start a print 1234\n") == 2, f"unexpected errors {errors!r}")
    return afterwards


def fails(service):
    answers(500)(service)
    return lambda output, errors: expect(b"ERROR" in errors and b"panicked at src/bin" not in output, describe(output, errors))


def posted(content):
    def ask(service, *_):
        response = service.request("POST", "/", body=content)
        expect((response.status, response.content) == (200, content), f"{response.status}, {len(response.content)} bytes")
    return ask


def proxied(service, address):
    response = service.request("POST", "/", [("url", f"http://{address}/echo"), ("status", "418")], MEGABYTE)
    expect((response.status, response.content) == (418, MEGABYTE), f"{response.status}, {len(response.content)} bytes")
    response = service.request()
    expect(response.status == 400, f"status {response.status}")


def proxy(service):
    answers(content=b"hello, world!")(service)
    for path, status in [("/early_drop", 200), ("/modify_fields/200", 200), ("/new_fields/200", 200), ("/new_fields/1000000", 500)]:
        found = service.request(path=path).status
        expect(found == status, f"{path}: status {found}")


def forwarded(service, address):
    response = service.request("GET", "/a?b", [("Host", address)])
    expect((response.status, response.getheader("x-wasmtime-test-uri")) == (200, "/a?b"), f"status {response.status}")


def streaming(service, address):
    for path in ["/echo", "/double-echo"]:
        response = service.request("POST", path, [("content-type", "a/b"), ("url", f"http://{address}/echo")], MEGABYTE)
        expect(response.status == 200 and response.getheader("content-type") == "a/b", f"{path}: status {response.status}")
        expect(response.content == MEGABYTE, f"{path}: {len(response.content)} bytes")
    urls = [f"http://{address}/{name}" for name in "abc"]
    response = service.request(path="/hash-all", headers=[("url", url) for url in urls])
    empty = base64.b64encode(hashlib.sha256().digest()).decode().rstrip("=")
    expected = sorted(f"{url}: {empty}" for url in urls)
    expect(sorted(response.content.decode().splitlines()) == expected, f"hashes {response.content!r}")


def body_modes(service):
    for mode in ["none", "read-0", "read-1", "rewrap"]:
        response = service.request("POST", "/", [("x-mode", mode)], b"hello")
        expected = b"ello" if mode == "read-1" else b"hello"
        expect((response.status, response.content) == (200, expected), f"{mode}: {response.status} {response.content!r}")
    response = service.request("POST", "/", [("x-mode", "trailers-error")], b"hello")
    expect(getattr(response, "cut_short", False), "the failed response looks complete")


def cut_short(content):
    def ask(service):
        response = service.request()
        expect(response.status == 200 and response.content == content, f"{response.status} {response.content!r}")
        expect(getattr(response, "cut_short", False), "the response looks complete")
    return ask


def visible(service):
    answers(content=b"")(service)
    return lambda output, _: expect(output == 2 * b"please see me\n", f"unexpected output {output!r}")


class Fifo(Serve):
    def check(self, tools, name, module, root, timeout):
        os.mkfifo(root / "fifo")
        super().check(tools, name, module, root, timeout)


def http(server=echo_server, **options):
    return Case(server=server, **options)


CASES = {
    "p1_cli_much_stdout": Case(["a", "10000"], stdout=b"a" * 10000),
    "p1_file_hardlink_across_perms": read_only(),
    "p1_file_rename_across_perms": read_only(),
    "p1_file_truncation_readonly": read_only(),
    "p1_path_rename_trailing_slashes": sandbox(),
    "p1_stat_extreme_host_mtime": Case(prepare=ancient),
    "p1_stdio_isatty": Terminal(),

    "p2_api_read_only": read_only({"bar.txt": b"And stood awhile in thought", "sub/x": b""}, "/", mount=None),
    "p2_cli_args": Case(["hello", "this", "", "is an argument", "with 🚩 emoji"]),
    "p2_cli_argv0": Case(["p2_cli_argv0.wasm"]),
    "p2_cli_directory_list": Case(mount="/", prepare=lambda root: write(root, LISTING)),
    "p2_cli_env": Case(environment={"frabjous": "day", "callooh": "callay"}, errno_mode=False),
    "p2_cli_exit_failure": Case(code=1),
    "p2_cli_exit_panic": Case(code=TRAPPED, stderr=b"Curiouser and curiouser!"),
    "p2_cli_exit_with_code": Case(code=42),
    "p2_cli_file_append": Case(mount="/", prepare=lambda root: write(root, {"bar.txt": POEM.split(b"|")[0] + b"\n"}), verify=appended),
    "p2_cli_file_dir_sync": files(bar_txt=POEM),
    "p2_cli_file_read": files(bar_txt=b"And stood awhile in thought"),
    "p2_cli_hello_stdout": Case(stdout=b"hello, world\n"),
    # wasmtime traps in 0.2, although `append` can report an error; the program does not expect one.
    "p2_cli_http_headers": Variants([Case([f"{version}-{kind}"], **({"stdout": b"error received\n"} if version == "p3" else
                                                                    {"code": TRAPPED, "stderr": b"entered unreachable code"}))
                                     for version in ["p2", "p3"] for kind in ["append", "append-empty", "append-same", "append-same-empty"]]),
    "p2_cli_initial_cwd": Case(options=["--cwd", "/sandbox"]),
    "p2_cli_many_resources": Case(options=["--max-resources", "100"], code=TRAPPED, stderr=RESOURCES),
    "p2_cli_much_stdout": Case(["a", "10000"], stdout=b"a" * 10000),
    "p2_cli_multiple_preopens": Case(mount=None, options=["--read-only-dir", "/::/a", "--read-only-dir", "/::/b", "--read-only-dir", "/::/c"]),
    "p2_cli_no_ip_name_lookup": Case(network=False),
    "p2_cli_no_tcp": Case(network=False),
    "p2_cli_no_udp": Case(network=False),
    "p2_cli_run_outgoing_body_chunk_size": Case(),
    "p2_cli_large_env": Case(environment={f"KEY{n}": "x" * 1024 for n in range(512)}),
    "p2_cli_sleep_forever": Case(options=["--timeout", "0.25"], code=TRAPPED, stderr=b"timed out"),
    "p2_cli_splice_stdin": Case(stdin=VERSE, stdout=b"before splice\n%s\ncompleted splicing %d bytes\n" % (VERSE, len(VERSE))),
    "p2_cli_stdin": Case(stdin=VERSE),
    "p2_cli_stdin_eisdir": DirectoryAsStdin(stderr=b"got expected ErrorCode::IsDirectory"),
    "p2_cli_stdin_empty": Case(stdin=b"not to be read"),
    "p2_cli_stdio_write_flushes": Talk(prompt(b"> ")),
    "p2_cli_stdout_epipe": Talk(hang_up, Case(stderr=b"got expected StreamError::Closed")),
    "p2_cli_stdout_write_too_much": Case(code=TRAPPED, stdout=b"", stderr=EXCESS),
    # The program does not ask how much it may write, which is a reason to trap. wasmtime lets the small write pass.
    "p2_cli_stdout_write_zeros_to_sink": Variants([Case(["0"], stdout=b"")] + [Case([size], code=TRAPPED, stdout=b"", stderr=EXCESS)
                                                                               for size in ["100", "10000000000"]]),
    "p2_file_hardlink_across_perms": read_only(),
    "p2_file_rename_across_perms": read_only(),
    "p2_file_stream_not_permitted": read_only({"stream-perms.txt": b"stream permission test\n"}),
    "p2_file_truncation_readonly": read_only(),
    "p2_path_rename_trailing_slashes": sandbox(),
    "p2_pollable_traps": Case(code=TRAPPED, stderr=b"empty"),
    "p2_stream_pollable_traps": Case(code=TRAPPED, stderr=b"in use"),
    "p2_udp_send_too_much": Case(code=TRAPPED, stderr=EXCESS),
    "p2_write_too_much": Case(code=TRAPPED, stderr=EXCESS),
    "p2_http_outbound_body_write_backpressure": http(code=TRAPPED, stderr=EXCESS),

    "p3_cli_hello_stdout": Case(stdout=b"hello, world\n"),
    "p3_cli_hello_stdout_post_return": Case(stdout=b"hello, world\n"),
    "p3_cli": Case(name="p3_cli.component"),
    "p3_cli_deny_listen": Case(network=False, options=["--allow-connect"]),
    "p3_cli_many_tasks": Case(options=["--max-resources", "100"], code=TRAPPED, stderr=RESOURCES),
    "p3_cli_much_stdout": Case(["a", "1000"], stdout=b"a" * 1000),
    "p3_cli_random_limits": Variants([Case([kind, "256"]) for kind in ["random", "insecure"]]),
    "p3_cli_read_stdin": Case(stdin=b"hello!"),
    "p3_cli_stdout_flush": Talk(prompt(b"READY", b"x")),
    "p3_file_hardlink_across_perms": read_only(),
    "p3_file_rename_across_perms": read_only(),
    "p3_file_truncation_readonly": read_only(),
    "p3_large_stdio_write": Case([".", "100000"], stdout=bytes(100000)),
    "p3_path_rename_trailing_slashes": sandbox(),

    "p2_api_proxy": Serve(proxy),
    "p2_api_proxy_forward_request": Serve(forwarded, server=echo_server),
    "p2_api_proxy_streaming": Serve(streaming, server=echo_server),
    "p2_cli_serve_authority_and_scheme": Serve(authority),
    "p2_cli_serve_echo_env": Serve(echo_env, ["--env=FOO=bar"]),
    "p2_cli_serve_hello_world": Serve(hosts),
    "p2_cli_serve_return_before_set": Serve(fails),
    "p2_cli_serve_sleep": Serve(fails, ["--timeout", "0.2"]),
    "p2_cli_serve_trailers_result": Serve(trailers),
    "p2_cli_serve_trap_before_set": Serve(fails),
    "p2_cli_serve_with_print": Serve(prints),
    "p2_cli_serve_write_too_much": Serve(fails),
    "p3_api_proxy": Serve(answers(content=b"hello, world!")),
    "p3_cli_serve_authority_and_scheme": Serve(authority),
    "p3_cli_serve_hello_world": Serve(hosts),
    "p3_cli_serve_post_return": Serve(visible),
    # Opening a FIFO never waits in awsm, so the program finishes.
    "p3_cli_serve_post_return_blocking_open": Fifo(answers_once(b"done"), ["--timeout", "1", "--dir", "{root}::/"]),
    "p3_cli_serve_post_return_spin": Serve(cut_short(b""), ["--timeout", "1", "--fuel", "100000000"]),
    "p3_cli_serve_post_return_stream": Serve(answers(content=b"123")),
    "p3_cli_serve_sleep": Serve(fails, ["--timeout", "0.2"]),
    "p3_http_echo": Serve(posted(MEGABYTE)),
    "p3_http_forward_body": Serve(body_modes),
    "p3_http_proxy": Serve(proxied, server=echo_server),

    "p3_http_middleware": Embedded(["p3_http_echo"]),
    "p3_http_middleware_with_chain": Embedded(["p3_http_echo"]),
    **{name: Embedded() for name in [
        "p2_api_reactor", "p2_api_time", "p2_cli_hostcall_fuel", "p2_cli_invoke_async", "p2_cli_serve_config", "p2_cli_serve_keyvalue",
        "p2_environment_named_imports", "p2_http_named_imports", "p2_http_outbound_request_missing_path_and_query",
        "p3_environment_named_imports", "p3_http_api_bench", "p3_http_extensions", "p3_http_forbidden_headers", "p3_http_named_imports",
        "p3_http_outbound_request_content_length_buffered", "p3_http_outbound_request_missing_path_and_query", "p3_sockets_udp_send_race",
    ]},
}
for version in ["p2", "p3"]:
    for name in ["get", "post", "put", "large_post", "long_path", "unknown_method", "unsupported_scheme", "invalid_port", "invalid_dnsname",
                 "response_build", "content_length", "timeout"]:
        CASES[f"{version}_http_outbound_request_{name}"] = http()
    for name in ["invalid_version", "invalid_header"]:
        CASES[f"{version}_http_outbound_request_{name}"] = http(http2_server)
    CASES[f"{version}_http_outbound_request_first_byte_timeout"] = http(lambda: raw_server(5, b"HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n"))
    CASES[f"{version}_http_outbound_request_between_bytes_timeout"] = http(lambda: raw_server(FIRST_CHUNK, 5, b"6\r\nsecond\r\n0\r\n\r\n"))
    CASES[f"{version}_http_outbound_request_forward_duplicate_content_length"] = http(lambda: raw_server(*DUPLICATE_LENGTH))
CASES["p2_http_outbound_request_content_length_excess"] = http()
CASES["p3_http_outbound_request_chunk_size"] = http()
CASES["p3_http_drop_transmit"] = http()
