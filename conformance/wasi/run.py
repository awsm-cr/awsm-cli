#!/usr/bin/env python3
"""Runs the official WASI testsuite against the awsm CLI and enforces the result.

Uses the prebuilt test binaries of WebAssembly/wasi-testsuite, pinned in
SUITE_REF. Only its data is used; none of its scripts run. Every test runs in
its own process on a private copy of its fixture directory. The run fails
unless the set of failing tests is exactly what `known_failures.txt` lists:
new failures fail the build, and so do stale entries.
"""
import argparse, collections, concurrent.futures as cf, glob, http.client, http.server
import json, os, queue, re, shutil, signal, socket, subprocess, sys, tempfile, threading, urllib.parse
HERE = os.path.dirname(os.path.abspath(__file__))
SUITE_REF = "de056c60895ff589996da758c91200cda41feebe"

def git(*a): subprocess.run(["git", *a], check=True, stdout=subprocess.DEVNULL)

def fetch(work):
    d = os.path.join(work, "wasi-testsuite")
    if not os.path.isdir(os.path.join(d, ".git")):
        os.makedirs(d, exist_ok=True); git("init", "-q", d)
        git("-C", d, "remote", "add", "origin", "https://github.com/WebAssembly/wasi-testsuite.git")
    if subprocess.run(["git", "-C", d, "cat-file", "-e", SUITE_REF], stderr=subprocess.DEVNULL).returncode:
        git("-C", d, "fetch", "-q", "--depth", "1", "origin", SUITE_REF)
    git("-C", d, "checkout", "-q", "--force", SUITE_REF)
    return os.path.join(d, "tests")

class Failed(Exception): pass

class Endpoints(http.server.BaseHTTPRequestHandler):
    """The upstream server described by a test's `servers` section."""
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass

    def body(self):
        if "chunked" not in (self.headers.get("Transfer-Encoding") or "").lower():
            return self.rfile.read(int(self.headers.get("Content-Length") or 0)), []
        data = b""
        while (size := int(self.rfile.readline().split(b";")[0] or b"0", 16)):
            data += self.rfile.read(size); self.rfile.read(2)
        trailers = []
        while (line := self.rfile.readline()) not in (b"", b"\r\n", b"\n"):
            k, _, v = line.decode().partition(":"); trailers.append((k.strip().lower(), v.strip()))
        return data, trailers

    def handle_any(self):
        data, trailers = self.body()
        e = self.server.routes.get((self.command, self.path))
        if e is None: return self.reply(404, [], b"")
        mode = e.get("mode", "fixed")
        if mode == "echo-body": return self.reply(200, [], data)
        if mode == "echo-headers":
            h = [("x-request-method", self.command), ("x-request-path", self.path)]
            h += [("x-echo-" + k.lower(), v) for k, v in self.headers.items()]
            h += [("x-trailer-" + k, v) for k, v in trailers]
            return self.reply(200, h, b"")
        r = e["response"]; headers = list(r.get("headers", {}).items())
        if "chunks" in r: self.chunked(r["status"], headers, r["chunks"], r.get("trailers", {}))
        else: self.reply(r["status"], headers, r.get("body", "").encode())
    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = do_HEAD = do_OPTIONS = handle_any

    def start(self, status, headers):
        self.send_response(status); self.close_connection = True
        for k, v in headers + [("Connection", "close")]: self.send_header(k, v)
    def reply(self, status, headers, data):
        self.start(status, headers + [("Content-Length", str(len(data)))]); self.end_headers()
        if self.command != "HEAD": self.wfile.write(data)
    def chunked(self, status, headers, chunks, trailers):
        extra = [("Trailer", ", ".join(trailers))] if trailers else []
        self.start(status, headers + [("Transfer-Encoding", "chunked")] + extra); self.end_headers()
        for c in chunks: self.wfile.write(b"%x\r\n%s\r\n" % (len(c.encode()), c.encode()))
        self.wfile.write(b"0\r\n" + b"".join(f"{k}: {v}\r\n".encode() for k, v in trailers.items()) + b"\r\n")

class Process:
    """The guest process, with every blocking step bounded by *timeout*."""
    def __init__(self, argv, timeout):
        self.timeout = timeout; self.seen = {"stdout": b"", "stderr": b""}
        self.p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.q = {n: queue.Queue() for n in self.seen}
        for n in self.seen: threading.Thread(target=self.pump, args=(n,), daemon=True).start()
    def pump(self, name):
        f = getattr(self.p, name)
        while (b := os.read(f.fileno(), 65536)): self.q[name].put(b)
        self.q[name].put(b"")
    def more(self, name):
        try: b = self.q[name].get(timeout=self.timeout)
        except queue.Empty: raise Failed(f"timed out reading {name}, have {self.seen[name][-200:]!r}")
        self.seen[name] += b
        if not b: self.q[name].put(b"")
        return b
    def take(self, name, size):
        while len(self.seen[name]) < size and self.more(name): pass
        r, self.seen[name] = self.seen[name][:size], self.seen[name][size:]; return r
    def line(self, name):
        while b"\n" not in self.seen[name] and self.more(name): pass
        l, _, self.seen[name] = self.seen[name].partition(b"\n"); return l.decode()
    def wait(self):
        try: self.p.stdin.close()
        except BrokenPipeError: pass
        try: code = self.p.wait(self.timeout)
        except subprocess.TimeoutExpired: raise Failed("timed out")
        for n in self.seen:
            while self.more(n): pass
        return code
    def kill(self):
        if self.p.poll() is None: self.p.kill()
        self.p.wait()

def operations(spec):
    if "operations" in spec: return spec["operations"]
    ops = [dict(type="run", args=spec.get("args", []), env=spec.get("env", {}), root=spec.get("root"))]
    ops += [dict(type="read", id=i, payload=spec[i]) for i in ("stdout", "stderr") if i in spec]
    return ops + [dict(type="wait", exit_code=spec.get("exit_code", 0))]

def serve(spec, cleanup):
    env = {}
    for s in spec.get("servers", []):
        var = "HTTP_SERVER_" + s["name"].upper().replace("-", "_")
        if s.get("kind") == "closed":
            with socket.create_server(("127.0.0.1", 0)) as k: env[var] = "127.0.0.1:%d" % k.getsockname()[1]
            continue
        h = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Endpoints); h.daemon_threads = True
        h.routes = {(e["method"], e["path"]): e for e in s["endpoints"]}
        threading.Thread(target=h.serve_forever, daemon=True).start()
        cleanup += [h.server_close, h.shutdown]; env[var] = "127.0.0.1:%d" % h.server_address[1]
    return env

def request(url, op, timeout):
    u = urllib.parse.urlsplit(url); c = http.client.HTTPConnection(u.hostname, u.port, timeout=timeout)
    body = op.get("body"); body = body.encode() if body else None
    try:
        c.request(op.get("method", "GET"), op.get("path", "/"), body, op.get("headers", {})); r = c.getresponse()
        data, want = r.read(), op.get("response", {})
    except (OSError, http.client.HTTPException) as e: raise Failed(f"request {op['path']}: {e!r}")
    finally: c.close()
    if r.status != want.get("status", 200): raise Failed(f"{op['path']}: status {r.status}, body {data[:200]!r}")
    for k, v in want.get("headers", {}).items():
        if r.headers.get(k) != v: raise Failed(f"{op['path']}: header {k} is {r.headers.get(k)!r}")
    if "body" in want and data != want["body"].encode(): raise Failed(f"{op['path']}: body {data!r}")

def run_test(cli, wasm, timeout):
    spec = {}; j = wasm[:-5] + ".json"
    if os.path.exists(j): spec = json.load(open(j))
    cleanup = []; proc = None; sockets = {}; url = None
    tmp = tempfile.mkdtemp(prefix="awsm-wasi-"); cleanup.append(lambda: shutil.rmtree(tmp, ignore_errors=True))
    try:
        for op in operations(spec):
            kind = op["type"]
            if kind == "run":
                argv = [*cli, "serve", "--addr", "127.0.0.1:0"] if spec.get("world") == "wasi:http/service" else [*cli, "run"]
                if "http" in spec.get("proposals", []): argv += ["--allow-http", "--allow-private-network"]
                if "sockets" in spec.get("proposals", []): argv += ["--allow-network"]
                for k, v in {**op.get("env", {}), **serve(spec, cleanup)}.items(): argv += ["--env", f"{k}={v}"]
                if op.get("root"):
                    root = os.path.join(tmp, "root")
                    shutil.copytree(os.path.join(os.path.dirname(wasm), op["root"]), root, symlinks=True)
                    argv += ["--dir", root + "::/"]
                proc = Process(argv + [wasm, *op.get("args", [])], timeout); cleanup.append(proc.kill)
            elif kind == "write": proc.p.stdin.write(op["payload"].encode()); proc.p.stdin.flush()
            elif kind == "read":
                name = op.get("id", "stdout"); want = op.get("payload", "").encode(); got = proc.take(name, len(want))
                if got != want: raise Failed(f"{name} is {got!r}, expected {want!r}")
            elif kind == "wait":
                code = proc.wait()
                # A test may expect a failing guest; that must not be confused with awsm failing.
                if code != 0 and re.search(rb"^Error: ", proc.seen["stderr"], re.M): raise Failed(f"exit code {code}: awsm failed")
                if code != op.get("exit_code", 0): raise Failed(f"exit code {code}: {(proc.seen['stderr'] or proc.seen['stdout'])[-600:].decode('utf8', 'replace')}")
            elif kind == "connect":
                host, _, port = proc.line("stdout").strip().rpartition(":")
                if not port.isdigit(): raise Failed("guest printed no address")
                sockets[op.get("id", "server")] = s = socket.create_connection((host, int(port)), timeout); cleanup.append(s.close)
            elif kind == "send": sockets[op["id"]].sendall(op["payload"].encode())
            elif kind == "recv":
                want = op["payload"].encode(); got = b""
                while len(got) < len(want) and (b := sockets[op["id"]].recv(len(want) - len(got))): got += b
                if got != want: raise Failed(f"received {got!r}")
            elif kind == "request":
                while url is None:
                    l = proc.line("stderr")
                    if not l and proc.p.poll() is not None: raise Failed("server exited")
                    if "http://" in l: url = "http://" + l.split("http://", 1)[1].split()[0]
                request(url, op, timeout)
            elif kind == "kill": proc.p.send_signal(getattr(signal, op.get("signal", "SIGTERM")))
            else: raise Failed(f"unknown operation {kind}")
        return None
    except Failed as e:
        err = proc.seen["stderr"][-600:].decode("utf8", "replace") if proc else ""
        return f"{e}\n{err}" if err and err not in str(e) else str(e)
    except OSError as e: return repr(e)
    finally:
        for f in reversed(cleanup): f()

def check_control(cli, timeout):
    """Most tests only expect exit code 0, so refuse a CLI that reports success without running anything."""
    r = subprocess.run([cli, "run", os.path.join(HERE, "no-such-file.wasm")], capture_output=True, timeout=timeout)
    if r.returncode == 0 or not r.stderr: sys.exit(f"{cli} does not report failure for a missing module; is it the awsm executable?")

def main():
    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument("cli", help="awsm executable"); a.add_argument("--work", default=os.path.join(HERE, ".work"))
    a.add_argument("--filter", default="", help="only tests whose name contains this")
    a.add_argument("--known", default=os.path.join(HERE, "known_failures.txt"))
    a.add_argument("--update", action="store_true", help="rewrite the known-failures list")
    a.add_argument("--timeout", type=float, default=20); a.add_argument("-j", type=int, default=os.cpu_count())
    a.add_argument("-v", action="store_true", help="print each failure"); o = a.parse_args()
    o.cli = os.path.abspath(o.cli); check_control(o.cli, o.timeout)
    tests = {}; root = fetch(o.work)
    for w in glob.glob(os.path.join(root, "*", "testsuite", "*", "*.wasm")):
        language, _, target, name = os.path.relpath(w, root).split(os.sep); tests[f"{target}/{language}/{name[:-5]}"] = w
    if len(tests) < 100: sys.exit("testsuite is incomplete")
    chosen = {k: v for k, v in sorted(tests.items()) if o.filter in k}
    total, bad, failed = collections.Counter(), collections.Counter(), set()
    with cf.ThreadPoolExecutor(o.j) as ex:
        for name, error in zip(chosen, ex.map(lambda w: run_test([o.cli], w, o.timeout), chosen.values())):
            suite = name.rsplit("/", 1)[0]; total[suite] += 1
            if error:
                bad[suite] += 1; failed.add(name)
                if o.v: print(f"FAIL {name}\n     " + error.strip().replace("\n", "\n     "))
    for s in sorted(total): print(f"{s:32}{total[s] - bad[s]:4}/{total[s]}")
    print(f"{'TOTAL':32}{sum(total.values()) - len(failed):4}/{sum(total.values())}")
    if o.update: open(o.known, "w").write("".join(f"{x}\n" for x in sorted(failed))); return 0
    known = {l.strip() for l in open(o.known) if l.strip()} if os.path.exists(o.known) else set()
    if known - set(tests): sys.exit(f"unknown tests in known failures: {sorted(known - set(tests))}")
    known &= set(chosen); new, stale = sorted(failed - known), sorted(known - failed)
    for x in new: print("NEW FAILURE", x)
    for x in stale: print("NOW PASSES (remove from known failures)", x)
    if new or stale: return 1
    print("OK" if not known else f"OK with {len(known)} known failures"); return 0
if __name__ == "__main__": sys.exit(main())
