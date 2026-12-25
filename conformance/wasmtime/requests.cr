require "base64"
require "digest/sha256"
require "./program"

# What to ask programs that `awsm serve` runs. The second argument of each is the address
# of a server that echoes requests, for programs that have one.
module Requests
  extend self

  MEGABYTE = Bytes.new(1 << 20) { |n| ((n + 1) * 251 % 256).to_u8 }

  # Asks twice, because every request gets an instance of its own.
  def answers(status : Int32 = 200, content : String? = nil, times : Int32 = 2) : Serve::Ask
    Serve::Ask.new do |service, _|
      times.times do
        response = service.request
        expect(response.status == status, "status #{response.status}")
        expect(content.nil? || response.text == content, "content #{response.text.inspect}")
      end
    end
  end

  # The response has to break off after *content*.
  def cut_short(content : String) : Serve::Ask
    Serve::Ask.new do |service, _|
      response = service.request
      expect(response.status == 200 && response.text == content, "#{response.status} #{response.text.inspect}")
      expect(response.cut_short?, "the response looks complete")
    end
  end

  def echo_env(service : Service, address : String) : Nil
    { {"FOO", "bar"}, {"BAR", nil} }.each do |name, value|
      response = service.request(fields: [{"env", name}])
      expect(response.status == 200 && response["env"]? == value, "#{name}: #{response.status} #{response["env"]?}")
    end
  end

  # RFC 9112, section 3.2
  def hosts(service : Service, address : String) : Nil
    answers(content: "Hello, WASI!").call(service, address)
    valid = ["localhost", "example.com:8080", "[::1]"]
    invalid = ["a.example\r\nHost: b.example", "\x80", "user@evil.com", "example.com:abc", "example.com:", "example.com:65536", ":8080"]
    requests = valid.map { |host| {200, "GET / HTTP/1.1\r\nHost: #{host}\r\n\r\n"} }
    requests.concat(invalid.map { |host| {400, "GET / HTTP/1.1\r\nHost: #{host}\r\n\r\n"} })
    requests << {400, "GET / HTTP/1.1\r\n\r\n"}
    requests << {400, "GET http://localhost/ HTTP/1.1\r\n\r\n"}
    requests << {200, "GET http://localhost/ HTTP/1.1\r\nHost: localhost\r\n\r\n"}
    requests << {400, "GET http://user@localhost/ HTTP/1.1\r\nHost: localhost\r\n\r\n"}
    requests.each do |status, request|
      response = service.raw(request.to_slice)
      expect(response.starts_with?("HTTP/1.1 #{status}"), "#{request.inspect}: #{response[0, 60].inspect}")
    end
  end

  def authority(service : Service, address : String) : Nil
    answers.call(service, address)
    response = service.raw("GET http://localhost/ HTTP/1.1\r\nHost: localhost\r\n\r\n".to_slice)
    expect(response.starts_with?("HTTP/1.1 200"), response.inspect)
  end

  def trailers(service : Service, address : String) : Nil
    head = "POST / HTTP/1.1\r\nHost: a\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n"
    malformed = [": v\r\n\r\n", "NoColonHere\r\n\r\n", "X-A: a\0b\r\n\r\n", "0\r\n\r\n"]
    results = malformed.to_h { |rest| {rest, "trailers=error-code=ErrorCode::HttpProtocolError"} }
    results["\r\n"] = "trailers=none"
    results["X-A: b\r\n\r\n"] = "trailers=field-count=1"
    results.each do |rest, expected|
      response = service.raw((head + rest).to_slice)
      expect(response.includes?(expected), "#{rest.inspect}: #{response.inspect}")
    end
  end

  # The response is what was sent.
  def posted(service : Service, address : String) : Nil
    check_content(service.request("POST", "/", content: MEGABYTE), 200)
  end

  def proxied(service : Service, address : String) : Nil
    check_content(service.request("POST", "/", [{"url", "http://#{address}/echo"}, {"status", "418"}], MEGABYTE), 418)
    response = service.request
    expect(response.status == 400, "status #{response.status}")
  end

  def proxy(service : Service, address : String) : Nil
    answers(content: "hello, world!").call(service, address)
    { {"/early_drop", 200}, {"/modify_fields/200", 200}, {"/new_fields/200", 200}, {"/new_fields/1000000", 500} }.each do |target, status|
      found = service.request("GET", target).status
      expect(found == status, "#{target}: status #{found}")
    end
  end

  def forwarded(service : Service, address : String) : Nil
    response = service.request("GET", "/a?b", [{"Host", address}])
    expect(response.status == 200 && response["x-wasmtime-test-uri"]? == "/a?b", "status #{response.status}")
  end

  def streaming(service : Service, address : String) : Nil
    %w(/echo /double-echo).each do |target|
      response = service.request("POST", target, [{"content-type", "a/b"}, {"url", "http://#{address}/echo"}], MEGABYTE)
      check_content(response, 200)
      expect(response["content-type"]? == "a/b", "#{target}: type #{response["content-type"]?}")
    end
    urls = %w(a b c).map { |name| "http://#{address}/#{name}" }
    response = service.request("GET", "/hash-all", urls.map { |url| {"url", url} })
    empty = Base64.strict_encode(Digest::SHA256.digest("")).rstrip('=')
    expect(response.text.lines.sort! == urls.map { |url| "#{url}: #{empty}" }, "hashes #{response.text.inspect}")
  end

  def body_modes(service : Service, address : String) : Nil
    {"none" => "hello", "read-0" => "hello", "read-1" => "ello", "rewrap" => "hello"}.each do |mode, expected|
      response = service.request("POST", "/", [{"x-mode", mode}], "hello".to_slice)
      expect(response.status == 200 && response.text == expected && !response.cut_short?, "#{mode}: #{response.status} #{response.text.inspect}")
    end
    response = service.request("POST", "/", [{"x-mode", "trailers-error"}], "hello".to_slice)
    expect(response.cut_short?, "the failed response looks complete")
  end

  private def check_content(response : HTTP1::Response, status : Int32) : Nil
    expect(response.status == status && response.content == MEGABYTE, "#{response.status}, #{response.content.size} bytes")
  end
end
