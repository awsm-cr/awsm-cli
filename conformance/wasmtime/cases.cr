require "./requests"

# How wasmtime's tests run its guest programs, and what they demand of them.
#
# Follows crates/wasi/tests, crates/wasi-http/tests and tests/all/cli_tests.rs of
# wasmtime. Programs that are not mentioned run with the defaults of `Case`.
module Cases
  extend self

  # Programs that need something awsm does not implement.
  EXCLUDED = %w(p2_tls_sample_application p3_tls_sample_application).to_h do |name|
    {name, "wasi:tls is a proposal at version 0.2.0-draft and 0.3.0-draft, and no part of any release of WASI"}
  end

  # Why awsm differs, and a part of what is reported because of that. If the timing can
  # make it do the same as wasmtime, it is not *certain*.
  record Difference, reason : String, report : String, certain : Bool = true

  # A request without a path is valid, and is for `/` (RFC 9112, 3.2.1). `path-with-query`: "When `none`, this represents
  # an empty Path and empty Query." WASI's test suite demands it, too: https://github.com/WebAssembly/WASI/issues/949
  NO_PATH = Difference.new("a request without a path asks for `/`; the program wants it to fail", "assertion failed: res.is_err()")
  # `set-authority`: "Fails if the string given is not a syntactically valid URI authority." An authority can have
  # user information (RFC 3986, 3.2), and WASI's test suite sets one. awsm refuses to send it.
  USER = Difference.new("`set-authority` accepts user information; the program wants it to be refused", %(Some("user@example.com")))

  # Programs that demand something else of wasmtime than WASI does of a host. The quotes
  # are from WASI's WIT files.
  DIFFERENT = {
    # `check-write`: "Returns the number of bytes permitted for the next call to `write`." Nothing demands that this is 0
    # after a write, and awsm's writes to files are done when they return.
    "p2_empty_write" => Difference.new("a write to a file is done at once, so there is never a pending one to wait for", "src/bin/p2_empty_write.rs:23"),
    # `last-operation-failed`: "After this, the stream will be closed. All future operations return `stream-error::closed`."
    "p2_http_outbound_request_content_length_excess" => Difference.new("a stream is closed after it failed; wasmtime repeats the failure", "request closed"),
    # `file-integrity-sync`: "The precise semantics of this operation have not yet been defined for WASI. At this time, it
    # should be interpreted as a request, and not a requirement."
    "p2_path_filestat" => Difference.new("awsm fulfils `file-integrity-sync`; the program wants it to be refused", "FILE_INTEGRITY_SYNC not supported"),
    # `link-at` takes "Flags determining the method of how the path is resolved", which can only be `symlink-follow`. The
    # program wants that to be refused with `invalid`.
    "p2_path_link"                                    => Difference.new("awsm follows links in `link-at` if asked to", "src/bin/p2_path_link.rs:178"),
    "p2_http_outbound_request_missing_path_and_query" => NO_PATH,
    "p3_http_outbound_request_missing_path_and_query" => NO_PATH,
    "p2_http_outbound_request_response_build"         => USER,
    "p3_http_outbound_request_response_build"         => USER,
    # `request.new`: "The returned future resolves to result of transmission of this request." The server gets the whole
    # request, which has no body, before it answers in HTTP/2; `client.send` reports that. The program for 0.2 checks it.
    # The server's answer may arrive while the guest is still ending its request, which then fails.
    "p3_http_outbound_request_invalid_version" => Difference.new("what a server answers is no failure of the request's transmission", "expected request transmission to fail: ()", certain: false),
    # "API's typically only return the errors documented per API combined with a couple of errors that are always possible:
    # - `unknown` - `access-denied`". The program wants `permanent-resolver-failure`, which is for EAI_FAIL.
    "p2_cli_no_ip_name_lookup" => Difference.new("without a network, a lookup is reported as denied, not as a failure of the resolver", %("access-denied")),
    # The program polls for 10 000 events, and runs with an option of wasmtime that makes this ENOMEM. awsm's limits are
    # fixed, 4096 events here, and reported like those of a system: poll(2) fails with EINVAL.
    "p1_cli_hostcall_fuel" => Difference.new("polling for too many events is invalid, not out of memory", "src/bin/p1_cli_hostcall_fuel.rs:94"),
    # `connect`: "this function only changes the local socket configuration and does not generate any network traffic."
    # What a filter forbids is sending, and nothing gets to the forbidden address. The program also wants `invalid-state`
    # for sending without an address, where `send` has `invalid-argument`: "The socket is not "connected" and no value for
    # `remote-address` was provided."
    "p3_sockets_udp_send_race" => Difference.new("connecting to a forbidden address works, only sending there is denied", "src/bin/p3_sockets_udp_send_race.rs:26"),
  }

  VERSE     = "So rested he by the Tumtum tree"
  THOUGHT   = "And stood awhile in thought"
  POEM      = ["'Twas brillig, and the slithy toves.", "Did gyre and gimble in the wabe;", "All mimsy were the borogoves,", "And the mome raths outgrabe."]
  LISTING   = %w(foo.txt bar.txt baz.txt sub/wow.txt sub/yay.txt)
  TRAPPED   = Case::TRAPPED
  EXCESS    = "permitted"
  RESOURCES = "too many"

  # Directories

  # Its directory is the root, and has these files.
  private def files(contents : Hash(String, String), verify : (String ->)? = nil) : Case
    Case.new(mount: "/", prepare: ->(root : String) { write(File.join(root, "scratch"), contents) }, verify: verify)
  end

  # It has another directory that it must not change.
  private def read_only(contents = {"test.txt" => "read only test file\n"}, guest : String = "readonly", mount : String? = ".") : Case
    prepare = ->(root : String) do
      write(File.join(root, "readonly"), contents)
      ["--read-only-dir", "#{root}/readonly::#{guest}"]
    end
    verify = ->(root : String) do
      found = Workspace.tree(File.join(root, "readonly")).reject { |_, (type, _)| type.directory? }
      expect(found == contents.transform_values { |text| {File::Type::File, text.to_slice} }, "the read-only directory was changed: #{found}")
    end
    Case.new(prepare: prepare, verify: verify, mount: mount)
  end

  # It must not move anything out of its other directory, or into it.
  private def sandbox : Case
    prepare = ->(root : String) do
      Dir.mkdir(File.join(root, "sandbox"))
      write(File.join(root, "outside"), {"secret" => "secret\n"})
      ["--dir", "#{root}/sandbox::sandbox"]
    end
    verify = ->(root : String) do
      expect(File.exists?(File.join(root, "outside/secret")), "`outside` was moved out of place")
      expect(!File.exists?(File.join(root, "sandbox/stolen")), "`outside` was moved into the sandbox")
    end
    Case.new(prepare: prepare, verify: verify)
  end

  # One of its files is as old as the file system allows.
  private def ancient : Case
    Case.new(prepare: ->(root : String) do
      write(File.join(root, "scratch"), {"extreme.dat" => "hello"})
      {Int64::MIN // 1_000_000_000, Int32::MIN.to_i64}.each do |seconds|
        time = Time.unix(seconds)
        File.utime(time, time, File.join(root, "scratch/extreme.dat"))
        break
      rescue File::Error
      end
      [] of String
    end)
  end

  private def write(directory : String, contents : Hash(String, String)) : Array(String)
    contents.each { |name, text| Workspace.write(File.join(directory, name), text) }
    [] of String
  end

  # Standard streams

  # It has to write this before it waits for input.
  private def prompt(text : String, answer : String = "") : Case
    Talk.new do |guest|
      found = String.new(guest.output.some)
      expect(found == text, "#{found.inspect} was written before waiting for input")
      guest.write(answer.to_slice)
      guest.close_input
    end
  end

  private def hang_up : Case
    Talk.new(errors: "got expected StreamError::Closed") do |guest|
      guest.output.some
      guest.output.hang_up
    end
  end

  private def variants(arguments : Array(String), & : String -> Case) : Variants
    Variants.new(arguments.to_h { |argument| {argument, yield argument} })
  end

  # HTTP

  FIRST_CHUNK      = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5\r\nfirst\r\n"
  DUPLICATE_LENGTH = "HTTP/1.1 200 OK\r\ncontent-length: 5\r\ncontent-length: 100\r\ntransfer-encoding: chunked\r\n\r\n0\r\n\r\n"

  private def http(code : Int32 = 0, errors : String = "", &server : -> Upstream) : Case
    Case.new(code: code, errors: errors, server: server)
  end

  private def http(code : Int32 = 0, errors : String = "") : Case
    http(code, errors) { Upstream.echo }
  end

  private def serve(ask : Serve::Ask, options : Array(String) = [] of String, **others) : Serve
    Serve.new(ask, options, **others)
  end

  # Answers with an error, and reports the reason.
  private def fails(options : Array(String) = [] of String) : Serve
    serve(Requests.answers(500), options, printed: ->(guest : Guest) do
      expect(String.new(guest.errors.bytes).includes?("ERROR"), "no error is reported")
      expect(!String.new(guest.output.bytes).includes?("panicked at src/bin"), "the guest panicked")
    end)
  end

  ECHO = -> { Upstream.echo }

  ALL = {
    "p1_cli_much_stdout"              => Case.new(["a", "10000"], output: ("a" * 10000).to_slice),
    "p1_file_hardlink_across_perms"   => read_only,
    "p1_file_rename_across_perms"     => read_only,
    "p1_file_truncation_readonly"     => read_only,
    "p1_path_rename_trailing_slashes" => sandbox,
    "p1_stat_extreme_host_mtime"      => ancient,
    "p1_stdio_isatty"                 => OnTerminal.new,

    "p2_api_read_only"      => read_only({"bar.txt" => THOUGHT, "sub/x" => ""}, "/", mount: nil),
    "p2_cli_args"           => Case.new(["hello", "this", "", "is an argument", "with 🚩 emoji"]),
    "p2_cli_argv0"          => Case.new(["p2_cli_argv0.wasm"]),
    "p2_cli_directory_list" => files(LISTING.to_h { |name| {name, ""} }),
    "p2_cli_env"            => Case.new(environment: {"frabjous" => "day", "callooh" => "callay"}, errno_mode: false),
    "p2_cli_exit_failure"   => Case.new(code: 1),
    "p2_cli_exit_panic"     => Case.new(code: TRAPPED, errors: "Curiouser and curiouser!"),
    "p2_cli_exit_with_code" => Case.new(code: 42),
    "p2_cli_file_append"    => files({"bar.txt" => "#{POEM[0]}\n"}, ->(root : String) do
      expect(File.read(File.join(root, "scratch/bar.txt")) == POEM.join { |line| "#{line}\n" }, "wrong content")
    end),
    "p2_cli_file_dir_sync" => files({"bar.txt" => POEM.join { |line| "#{line}|" }}),
    "p2_cli_file_read"     => files({"bar.txt" => THOUGHT}),
    "p2_cli_hello_stdout"  => Case.new(output: "hello, world\n".to_slice),
    # wasmtime traps in 0.2, although `append` can report an error; the program does not expect one.
    "p2_cli_http_headers" => variants(%w(p2 p3).flat_map { |version| %w(append append-empty append-same append-same-empty).map { |kind| "#{version}-#{kind}" } }) do |variant|
      variant.starts_with?("p3") ? Case.new([variant], output: "error received\n".to_slice) : Case.new([variant], code: TRAPPED, errors: "entered unreachable code")
    end,
    "p2_cli_initial_cwd"           => Case.new(options: ["--cwd", "/sandbox"]),
    "p2_cli_many_resources"        => Case.new(options: ["--max-resources", "100"], code: TRAPPED, errors: RESOURCES),
    "p2_cli_much_stdout"           => Case.new(["a", "10000"], output: ("a" * 10000).to_slice),
    "p2_cli_multiple_preopens"     => Case.new(mount: nil, options: %w(a b c).flat_map { |name| ["--read-only-dir", "/::/#{name}"] }),
    "p2_cli_no_ip_name_lookup"     => Case.new(network: false),
    "p2_cli_no_tcp"                => Case.new(network: false),
    "p2_cli_no_udp"                => Case.new(network: false),
    "p2_cli_large_env"             => Case.new(environment: (0...512).to_h { |n| {"KEY#{n}", "x" * 1024} }),
    "p2_cli_sleep_forever"         => Case.new(options: ["--timeout", "0.25"], code: TRAPPED, errors: "timed out"),
    "p2_cli_splice_stdin"          => Case.new(input: VERSE.to_slice, output: "before splice\n#{VERSE}\ncompleted splicing #{VERSE.bytesize} bytes\n".to_slice),
    "p2_cli_stdin"                 => Case.new(input: VERSE.to_slice),
    "p2_cli_stdin_eisdir"          => DirectoryAsInput.new(errors: "got expected ErrorCode::IsDirectory"),
    "p2_cli_stdin_empty"           => Case.new(input: "not to be read".to_slice),
    "p2_cli_stdio_write_flushes"   => prompt("> "),
    "p2_cli_stdout_epipe"          => hang_up,
    "p2_cli_stdout_write_too_much" => Case.new(code: TRAPPED, output: Bytes.empty, errors: EXCESS),
    # The program does not ask how much it may write, which is a reason to trap. wasmtime lets the small write pass.
    "p2_cli_stdout_write_zeros_to_sink" => variants(%w(0 100 10000000000)) do |size|
      size == "0" ? Case.new([size], output: Bytes.empty) : Case.new([size], code: TRAPPED, output: Bytes.empty, errors: EXCESS)
    end,
    "p2_file_hardlink_across_perms"            => read_only,
    "p2_file_rename_across_perms"              => read_only,
    "p2_file_stream_not_permitted"             => read_only({"stream-perms.txt" => "stream permission test\n"}),
    "p2_file_truncation_readonly"              => read_only,
    "p2_path_rename_trailing_slashes"          => sandbox,
    "p2_pollable_traps"                        => Case.new(code: TRAPPED, errors: "empty"),
    "p2_stream_pollable_traps"                 => Case.new(code: TRAPPED, errors: "in use"),
    "p2_udp_send_too_much"                     => Case.new(code: TRAPPED, errors: EXCESS),
    "p2_write_too_much"                        => Case.new(code: TRAPPED, errors: EXCESS),
    "p2_http_outbound_body_write_backpressure" => http(TRAPPED, EXCESS),

    "p3_cli_hello_stdout"             => Case.new(output: "hello, world\n".to_slice),
    "p3_cli_hello_stdout_post_return" => Case.new(output: "hello, world\n".to_slice),
    "p3_cli"                          => Case.new(file: "p3_cli.component"),
    "p3_cli_deny_listen"              => Case.new(network: false, options: ["--allow-connect"]),
    "p3_cli_many_tasks"               => Case.new(options: ["--max-resources", "100"], code: TRAPPED, errors: RESOURCES),
    "p3_cli_much_stdout"              => Case.new(["a", "1000"], output: ("a" * 1000).to_slice),
    "p3_cli_random_limits"            => variants(%w(random insecure)) { |kind| Case.new([kind, "256"]) },
    "p3_cli_read_stdin"               => Case.new(input: "hello!".to_slice),
    "p3_cli_stdout_flush"             => prompt("READY", "x"),
    "p3_file_hardlink_across_perms"   => read_only,
    "p3_file_rename_across_perms"     => read_only,
    "p3_file_truncation_readonly"     => read_only,
    "p3_large_stdio_write"            => Case.new([".", "100000"], output: Bytes.new(100_000)),
    "p3_path_rename_trailing_slashes" => sandbox,

    "p2_api_proxy"                      => serve(->Requests.proxy(Service, String)),
    "p2_api_proxy_forward_request"      => serve(->Requests.forwarded(Service, String), server: ECHO),
    "p2_api_proxy_streaming"            => serve(->Requests.streaming(Service, String), server: ECHO),
    "p2_cli_serve_authority_and_scheme" => serve(->Requests.authority(Service, String)),
    "p2_cli_serve_echo_env"             => serve(->Requests.echo_env(Service, String), ["--env=FOO=bar"]),
    "p2_cli_serve_hello_world"          => serve(->Requests.hosts(Service, String)),
    "p2_cli_serve_return_before_set"    => fails,
    "p2_cli_serve_sleep"                => fails(["--timeout", "0.2"]),
    "p2_cli_serve_trailers_result"      => serve(->Requests.trailers(Service, String)),
    "p2_cli_serve_trap_before_set"      => fails,
    "p2_cli_serve_with_print"           => serve(Requests.answers, printed: ->(guest : Guest) do
      text = "this is half a print to std%s\n\nafter empty\n"
      output, errors = String.new(guest.output.bytes), String.new(guest.errors.bytes)
      expect(output == (text % "out") * 2, "unexpected output")
      expect(errors.scan((text % "err") + "start a print 1234\n").size == 2, "unexpected errors")
    end),
    "p2_cli_serve_write_too_much"       => fails,
    "p3_api_proxy"                      => serve(Requests.answers(content: "hello, world!")),
    "p3_cli_serve_authority_and_scheme" => serve(->Requests.authority(Service, String)),
    "p3_cli_serve_hello_world"          => serve(->Requests.hosts(Service, String)),
    "p3_cli_serve_post_return"          => serve(Requests.answers(content: ""), printed: ->(guest : Guest) do
      expect(String.new(guest.output.bytes) == "please see me\n" * 2, "unexpected output")
    end),
    # Opening a FIFO never waits in awsm, so the program finishes.
    "p3_cli_serve_post_return_blocking_open" => serve(Requests.answers(content: "done", times: 1), ["--timeout", "1", "--dir", "{root}::/"],
      prepare: ->(root : String) { Driver.run!("mkfifo", [File.join(root, "fifo")]); nil }),
    "p3_cli_serve_post_return_spin"   => serve(Requests.cut_short(""), ["--timeout", "1", "--fuel", "100000000"]),
    "p3_cli_serve_post_return_stream" => serve(Requests.answers(content: "123")),
    "p3_cli_serve_sleep"              => fails(["--timeout", "0.2"]),
    "p3_http_echo"                    => serve(->Requests.posted(Service, String)),
    "p3_http_forward_body"            => serve(->Requests.body_modes(Service, String)),
    "p3_http_proxy"                   => serve(->Requests.proxied(Service, String), server: ECHO),

    "p3_http_middleware"            => Embedded.new(["p3_http_echo"]),
    "p3_http_middleware_with_chain" => Embedded.new(["p3_http_echo"]),
  } of String => Program

  %w(p2_api_reactor p2_api_time p2_cli_hostcall_fuel p2_cli_invoke_async p2_cli_serve_config p2_cli_serve_keyvalue
    p2_environment_named_imports p2_http_named_imports p2_http_outbound_request_missing_path_and_query
    p3_environment_named_imports p3_http_api_bench p3_http_extensions p3_http_forbidden_headers p3_http_named_imports
    p3_http_outbound_request_content_length_buffered p3_http_outbound_request_missing_path_and_query
    p3_sockets_udp_send_race).each { |name| ALL[name] = Embedded.new }

  %w(p2_http_outbound_request_content_length_excess p3_http_outbound_request_chunk_size p3_http_drop_transmit).each { |name| ALL[name] = http }
  %w(p2 p3).each do |version|
    requests = "#{version}_http_outbound_request"
    %w(get post put large_post long_path unknown_method unsupported_scheme invalid_port invalid_dnsname response_build content_length
      timeout).each { |name| ALL["#{requests}_#{name}"] = http }
    %w(invalid_version invalid_header).each { |name| ALL["#{requests}_#{name}"] = http { Upstream.http2 } }
    ALL["#{requests}_first_byte_timeout"] = http { Upstream.raw(5.seconds, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n") }
    ALL["#{requests}_between_bytes_timeout"] = http { Upstream.raw(FIRST_CHUNK, 5.seconds, "6\r\nsecond\r\n0\r\n\r\n") }
    ALL["#{requests}_forward_duplicate_content_length"] = http { Upstream.raw(DUPLICATE_LENGTH) }
  end
end
