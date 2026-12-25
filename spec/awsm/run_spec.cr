require "../spec_helper"

# Prints what args_get or environ_get stores: every string, NUL-terminated.
private def dump(call : String) : String
  <<-WAT
    (module
      (import "wasi_snapshot_preview1" "#{call}_sizes_get" (func (param i32 i32) (result i32)))
      (import "wasi_snapshot_preview1" "#{call}_get" (func (param i32 i32) (result i32)))
      (import "wasi_snapshot_preview1" "fd_write" (func (param i32 i32 i32 i32) (result i32)))
      (memory 1)
      (export "memory" (memory 0))
      (func
        i32.const 0 i32.const 4 call 0 drop
        i32.const 1024 i32.const 4096 call 1 drop
        i32.const 8 i32.const 4096 i32.store
        i32.const 12 i32.const 4 i32.load i32.store
        i32.const 1 i32.const 8 i32.const 1 i32.const 16 call 2 drop)
      (export "_start" (func 3)))
    WAT
end

# Copies up to 100 bytes of stdin to stderr, then exits with 7.
private CAT = <<-WAT
  (module
    (import "wasi_snapshot_preview1" "fd_read" (func (param i32 i32 i32 i32) (result i32)))
    (import "wasi_snapshot_preview1" "fd_write" (func (param i32 i32 i32 i32) (result i32)))
    (import "wasi_snapshot_preview1" "proc_exit" (func (param i32)))
    (memory 1)
    (export "memory" (memory 0))
    (func
      i32.const 0 i32.const 1024 i32.store
      i32.const 4 i32.const 100 i32.store
      i32.const 0 i32.const 0 i32.const 1 i32.const 4 call 0 drop
      i32.const 2 i32.const 0 i32.const 1 i32.const 8 call 1 drop
      i32.const 7 call 2)
    (export "_start" (func 3)))
  WAT

# Exits with the errno of creating "new" in the first preopened directory.
private MKDIR = <<-WAT
  (module
    (import "wasi_snapshot_preview1" "path_create_directory" (func (param i32 i32 i32) (result i32)))
    (import "wasi_snapshot_preview1" "proc_exit" (func (param i32)))
    (memory 1)
    (export "memory" (memory 0))
    (data (i32.const 0) "new")
    (func i32.const 3 i32.const 0 i32.const 3 call 0 call 1)
    (export "_start" (func 2)))
  WAT

describe "awsm run" do
  it "passes the file name and the arguments, and nothing else" do
    with_module(dump("args")) do |path|
      awsm("run", path, "one", "--two", "-i").should eq Outcome.new(0, "program.wasm\0one\0--two\0-i\0", "")
      awsm("run", "-i", path, "one").output.should eq "program.wasm\0one\0"
    end
  end

  it "passes only the environment it was given" do
    with_module(dump("environ")) do |path|
      awsm("run", path).output.should eq ""
      awsm("run", "--env", "A=1", "--env", "B=x=y", path).output.should eq "A=1\0B=x=y\0"
      ENV["AWSM_SPEC_VARIABLE"] = "host"
      begin
        awsm("run", "--env", "AWSM_SPEC_VARIABLE", "--env", "AWSM_SPEC_UNSET", path).output.should eq "AWSM_SPEC_VARIABLE=host\0"
      ensure
        ENV.delete("AWSM_SPEC_VARIABLE")
      end
    end
  end

  it "connects the standard streams and returns the exit code" do
    with_module(CAT) { |path| awsm("run", path, input: "hello").should eq Outcome.new(7, "", "hello") }
  end

  it "gives access to directories" do
    with_module(MKDIR) do |path|
      root = File.dirname(path)
      created = File.join(root, "new")
      awsm("run", path).code.should eq 8 # badf
      awsm("run", "--read-only-dir", root, path).code.should_not eq 0
      Dir.exists?(created).should be_false
      awsm("run", "--dir", "#{root}::/", path).code.should eq 0
      Dir.exists?(created).should be_true
      awsm("run", "--dir", File.join(root, "missing"), path).code.should eq 1
    end
  end

  it "hands over listening sockets" do
    fdstat = <<-WAT
      (module
        (import "wasi_snapshot_preview1" "fd_fdstat_get" (func (param i32 i32) (result i32)))
        (memory 1)
        (export "memory" (memory 0))
        (func (result i32) i32.const 3 i32.const 0 call 0 drop i32.const 0 i32.load8_u)
        (export "main" (func 1)))
      WAT
    with_module(fdstat) { |path| awsm("run", "--tcp-listen", "127.0.0.1:0", path).code.should eq 6 } # socket_stream
  end

  it "escapes control characters in names of the program" do
    name = "a\\1b[2J\\0ab\\e2\\80\\aec"
    with_module("(module (func (export \"_start\") call 1) (func (export \"#{name}\") unreachable))") do |path|
      awsm("run", path).error.should contain "\n  at a\\u001B[2J\\u000Ab\\u202Ec ("
    end
    with_module("(module (import \"m\" \"#{name}\" (func)))") do |path|
      error = awsm("run", path).error
      error.should contain "b\\u202Ec"
      error.should_not contain '\e'
    end
  end

  it "reports traps like wasmtime, and where they happened" do
    with_module("(module (func call 1) (func unreachable) (export \"_start\" (func 0)))") do |path|
      result = awsm("run", path)
      result.code.should eq 134
      result.output.should eq ""
      result.error.should match /\AError: wasm trap: unreachable\n  at func\[1\] \(0x[0-9a-f]+\)\n  at _start \(0x[0-9a-f]+\)\n\z/
    end
  end

  it "shows a limited number of calls" do
    with_module("(module (func call 0) (export \"_start\" (func 0)))") do |path|
      lines = awsm("run", path).error.lines
      lines.count(&.starts_with?("  at _start")).should eq 32
      lines.last.should match /\A  and \d+ more\z/
    end
  end

  it "stops a program that takes too long" do
    # Sleeps for a minute.
    wat = <<-WAT
      (module
        (import "wasi_snapshot_preview1" "poll_oneoff" (func (param i32 i32 i32 i32) (result i32)))
        (memory 1)
        (export "memory" (memory 0))
        (func
          i32.const 16 i32.const 1 i32.store
          i32.const 24 i64.const 60000000000 i64.store
          i32.const 0 i32.const 64 i32.const 1 i32.const 128 call 0 drop)
        (export "_start" (func 1)))
      WAT
    with_module(wat) do |path|
      started = Time.instant
      awsm("run", "--timeout", "0.05", path).should eq Outcome.new(134, "", "Error: wasm trap: timed out\n")
      (Time.instant - started).should be < 5.seconds
    end
    with_module("(module (func) (export \"_start\" (func 0)))") { |path| awsm("run", "--timeout", "60", path).code.should eq 0 }
  end

  it "stops at a time limit while it loads or compiles" do
    # The code cannot be reached, so running it would end at once.
    long = "(module (func (export \"_start\") return #{"(block (br_if 0 (i32.const 1)))" * 200_000}))"
    slow = Outcome.new(134, "", "Error: wasm trap: timed out\n")
    with_directory do |directory|
      path = File.join(directory, "program.wat")
      File.write(path, long)
      awsm("run", "--timeout", "0.001", path).should eq slow
      File.write(path, "(component (core #{long.lchop('(')})")
      awsm("run", "--timeout", "0.001", path).should eq slow
    end
    with_module(long) { |path| awsm("run", "--timeout", "0.001", path).should eq slow }
  end

  it "limits memories" do
    # Exits with 1 if the memory cannot grow by 1 MiB.
    wat = %[(module (memory 1) (func (result i32) i32.const 16 memory.grow i32.const -1 i32.eq) (export "main" (func 0)))]
    with_module(wat) do |path|
      awsm("run", path).code.should eq 0
      awsm("run", "--max-memory", "2", path).code.should eq 0
      awsm("run", "--max-memory", "1", path).code.should eq 1
    end
  end

  it "limits how many files a program opens" do
    # Exits with the errno of opening the first preopened directory again.
    wat = <<-WAT
      (module
        (import "wasi_snapshot_preview1" "path_open" (func (param i32 i32 i32 i32 i32 i64 i64 i32 i32) (result i32)))
        (memory 1)
        (export "memory" (memory 0))
        (data (i32.const 0) ".")
        (func (result i32) i32.const 3 i32.const 0 i32.const 0 i32.const 1 i32.const 2 i64.const 0 i64.const 0 i32.const 0 i32.const 8 call 0)
        (export "main" (func 1)))
      WAT
    with_module(wat) do |path|
      awsm("run", "--dir", File.dirname(path), "--max-resources", "5", path).code.should eq 0
      awsm("run", "--dir", File.dirname(path), "--max-resources", "4", path).code.should eq 33 # mfile
    end
  end

  it "lets a program start threads only if asked to" do
    # Exits with the sum of what three threads add, or 99 if there cannot be three.
    wat = <<-WAT
      (module
        (import "env" "memory" (memory 1 1 shared))
        (import "wasi" "thread-spawn" (func $spawn (param i32) (result i32)))
        (func (export "wasi_thread_start") (param i32 i32)
          (drop (i32.atomic.rmw.add (i32.const 0) (local.get 1)))
          (drop (memory.atomic.wait32 (i32.const 4) (i32.const 0) (i64.const -1))))
        (func (export "main") (result i32)
          (drop (call $spawn (i32.const 1)))
          (drop (call $spawn (i32.const 2)))
          (if (i32.lt_s (call $spawn (i32.const 4)) (i32.const 0)) (then (return (i32.const 99))))
          (loop $wait (br_if $wait (i32.ne (i32.atomic.load (i32.const 0)) (i32.const 7))))
          (i32.const 7)))
      WAT
    with_module(wat) do |path|
      awsm("run", path).code.should eq 1
      awsm("run", "--threads", "2", path).code.should eq 99
      awsm("run", "--threads", "3", path).code.should eq 7
      awsm("run", "--threads", "3", "--fuel", "1000", path).code.should eq 134
      awsm("run", "--threads", "0", path).code.should eq 2
    end
  end

  it "stops a program that runs out of fuel" do
    with_module("(module (func loop br 0 end) (export \"_start\" (func 0)))") do |path|
      result = awsm("run", "--fuel", "1000", path)
      result.code.should eq 134
      result.error.should contain "instruction limit exceeded"
    end
  end

  it "invokes an export with typed arguments" do
    wat = <<-WAT
      (module
        (func (param i32) (result i32) local.get 0)
        (func (param i64) (result i64) local.get 0)
        (func (param f64) (result f64) local.get 0 local.get 0 f64.add)
        (func (param f32) (result f32) local.get 0)
        (export "i32" (func 0)) (export "i64" (func 1)) (export "f64" (func 2)) (export "f32" (func 3)))
      WAT
    with_module(wat) do |path|
      awsm("run", "--invoke", "i32", path, "4294967295").output.should eq "-1\n"
      awsm("run", "--invoke", "i64", path, "-9223372036854775808").output.should eq "-9223372036854775808\n"
      awsm("run", "--invoke", "f64", path, "1.25").output.should eq "2.5\n"
      awsm("run", "--invoke", "f32", path, "0.5").output.should eq "0.5\n"
      awsm("run", "--invoke", "i32", path, "x").error.should contain "is not an i32"
      awsm("run", "--invoke", "i32", path).code.should eq 1
      awsm("run", "--invoke", "none", path).code.should eq 1
    end
  end

  it "refuses invalid modules, components and missing entry points" do
    with_module("(module (func (result i32) i64.const 1) (export \"_start\" (func 0)))") do |path|
      awsm("run", path).code.should eq 1
      File.write(path, Bytes[0x00, 0x61, 0x73, 0x6d, 0x0d, 0x00, 0x01, 0x00])
      result = awsm("run", path)
      result.code.should eq 1
      result.error.should contain "component does not export wasi:cli/run"
    end
    with_module("(module)") { |path| awsm("run", path).error.should eq "Error: Export not found: _start\n" }
  end

  it "runs text modules" do
    with_directory do |directory|
      path = File.join(directory, "seven.wat")
      File.write(path, %[(module (func (result i32) i32.const 7) (export "main" (func 0)))])
      awsm("run", path).code.should eq 7
    end
  end
end
