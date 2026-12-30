# -*- coding: utf-8 -*-
require 'net/http'
require 'uri'
require 'tmpdir'
require 'fluent/test/http_output_test'
require 'fluent/plugin/out_http'
require 'fluent/test/driver/output'
require 'fluent/test/helpers'
require_relative "./script/plugin/formatter_test"

require 'test/unit/rr'

module OS
  # ref. http://stackoverflow.com/questions/170956/how-can-i-find-which-operating-system-my-ruby-program-is-running-on
  def OS.windows?
    (/cygwin|mswin|mingw|bccwin|wince|emx/ =~ RUBY_PLATFORM) != nil
  end

  def OS.mac?
    (/darwin/ =~ RUBY_PLATFORM) != nil
  end

  def OS.unix?
    !OS.windows?
  end

  def OS.linux?
    OS.unix? and not OS.mac?
  end
end

class HTTPOutputTestBase < Test::Unit::TestCase
  include Fluent::Test::Helpers

  def self.port
    5126
  end

  def self.server_config
    config = {BindAddress: '127.0.0.1', Port: port}
    if ENV['VERBOSE']
      logger = WEBrick::Log.new(STDOUT, WEBrick::BasicLog::DEBUG)
      config[:Logger] = logger
      config[:AccessLog] = []
    end
    config
  end

  def self.test_http_client(**opts)
    opts = opts.merge(open_timeout: 1, read_timeout: 1)
    Net::HTTP.start('127.0.0.1', port, **opts)
  end

  # setup / teardown for servers
  def setup
    Fluent::Test.setup
    @posts = []
    @puts = []
    @prohibited = 0
    @requests = 0
    @auth = false
    @headers = {}
    @dummy_server_thread = Thread.new do
      srv = WEBrick::HTTPServer.new(self.class.server_config)
      begin
        allowed_methods = %w(POST PUT)
        srv.mount_proc('/api') { |req,res|
          @requests += 1
          unless allowed_methods.include? req.request_method
            res.status = 405
            res.body = 'request method mismatch'
            next
          end
          req.each do |key, value|
            @headers[key] = value
          end
          if @auth and req.header['authorization'][0] == 'Basic YWxpY2U6c2VjcmV0IQ==' # pattern of user='alice' passwd='secret!'
            # ok, authorized
          # pattern of bear #{Base64.encode64('secret token!')}
          elsif @auth and req.header['authorization'][0] == 'bearer c2VjcmV0IHRva2VuIQ=='
          # pattern of jwt
          # header: {
          #  "alg": "HS256",
          #  "typ": "JWT"
          # }
          # payload: {
          #   "iss": "Hoge Publisher",
          #   "sub": "Hoge User"
          # }
          # signature:
          #   HS256(base64UrlEncode(header)  + "." +
          #         base64UrlEncode(payload) + "." +
          #         secret)
          elsif @auth and req.header['authorization'][0] == 'jwt eyJhbGciOiJIUzI1NiJ9.eyJpc3MiOiJIb2dlIFB1Ymxpc2hlciIsInN1YiI6IkhvZ2UgVXNlciJ9.V2NL7YgCWNt5d3vTXFrcRLpRImO2cU2JZ4mQglqw3rE'
          elsif @auth
            res.status = 403
            @prohibited += 1
            next
          else
            # ok, authorization not required
          end

          expander = -> (req) {
            if req["Content-Encoding"] == "gzip"
              sio = StringIO.new(req.body)
              output = ""

              until sio.eof?
                gz = Zlib::GzipReader.new(sio)
                output << gz.read
                unused = gz.unused
                if unused
                  sio.pos -= unused.length
                end
              end
              output
            else
              req.body
            end
          }

          record = {:auth => nil, :path => req.path}
          if req.content_type == 'application/json'
            record[:json] = JSON.parse(expander.call(req))
          elsif req.content_type == 'text/plain'
            puts req
            record[:data] = expander.call(req)
          elsif req.content_type == 'application/octet-stream'
            record[:data] = expander.call(req)
          elsif req.content_type == 'application/x-ndjson'
            data = []
            expander.call(req).each_line { |l|
              data << JSON.parse(l)
            }
            record[:x_ndjson] = data
          else
            record[:form] = Hash[*(req.body.split('&').map{|kv|kv.split('=')}.flatten)]
          end

          instance_variable_get("@#{req.request_method.downcase}s").push(record)

          res.status = 200
        }
        srv.mount_proc('/modified-api') { |req,res|
          res.status = 303
          res.body = 'See other'
        }
        srv.mount_proc('/') { |req,res|
          res.status = 200
          res.body = 'running'
        }
        srv.start
      ensure
        srv.shutdown
      end
    end

    # to wait completion of dummy server.start()
    require 'thread'
    cv = ConditionVariable.new
    watcher = Thread.new {
      connected = false
      while not connected
        begin
          client = self.class.test_http_client
          client.request_get('/')
          connected = true
        rescue Errno::ECONNREFUSED
          sleep 0.1
        rescue StandardError => e
          p e
          sleep 0.1
        end
      end
      cv.signal
    }
    mutex = Mutex.new
    mutex.synchronize {
      cv.wait(mutex)
    }
  end

  def test_dummy_server
    client = self.class.test_http_client
    post_header = { 'Content-Type' => 'application/x-www-form-urlencoded' }

    assert_equal '200', client.request_get('/').code
    assert_equal '200', client.request_post('/api/service/metrics/hoge', 'number=1&mode=gauge', post_header).code

    assert_equal 1, @posts.size

    assert_equal '1', @posts[0][:form]['number']
    assert_equal 'gauge', @posts[0][:form]['mode']
    assert_nil @posts[0][:auth]

    assert_equal '303', client.request_get('/modified-api').code

    @auth = true

    assert_equal '403', client.request_post('/api/service/metrics/pos', 'number=30&mode=gauge', post_header).code

    req_with_auth = lambda do |number, mode, user, pass|
      req = Net::HTTP::Post.new("/api/service/metrics/pos")
      req.content_type = 'application/x-www-form-urlencoded'
      req.basic_auth user, pass
      req.set_form_data({'number'=>number, 'mode'=>mode})
      req
    end

    assert_equal '403', client.request(req_with_auth.call(500, 'count', 'alice', 'wrong password!')).code

    assert_equal '403', client.request(req_with_auth.call(500, 'count', 'alice', 'wrong password!')).code

    assert_equal 1, @posts.size

    assert_equal '200', client.request(req_with_auth.call(500, 'count', 'alice', 'secret!')).code

    assert_equal 2, @posts.size

  end

  def teardown
    @dummy_server_thread.kill
    @dummy_server_thread.join
  end

  def create_driver(conf)
    Fluent::Test::Driver::Output.new(Fluent::Plugin::HTTPOutput).configure(conf)
  end
end

class HTTPOutputTest < HTTPOutputTestBase
  CONFIG = %[
    endpoint_url http://127.0.0.1:#{port}/api/
  ]

  CONFIG_QUERY_PARAM = %[
    endpoint_url http://127.0.0.1:#{port}/api?foo=bar&baz=qux
  ]

  CONFIG_JSON = %[
    endpoint_url http://127.0.0.1:#{port}/api/
    serializer json
  ]

  CONFIG_TEXT = %[
    endpoint_url http://127.0.0.1:#{port}/api/
    serializer text
  ]

  CONFIG_RAW = %[
    endpoint_url http://127.0.0.1:#{port}/api/
    serializer raw
  ]

  CONFIG_PUT = %[
    endpoint_url http://127.0.0.1:#{port}/api/
    http_method put
  ]

  CONFIG_HTTP_ERROR = %[
    endpoint_url https://127.0.0.1:#{port - 1}/api/
  ]

  CONFIG_HTTP_ERROR_SUPPRESSED = %[
    endpoint_url https://127.0.0.1:#{port - 1}/api/
    raise_on_error false
  ]

  RATE_LIMIT_MSEC = 1200

  CONFIG_RATE_LIMIT = %[
    endpoint_url http://127.0.0.1:#{port}/api/
    rate_limit_msec #{RATE_LIMIT_MSEC}
  ]

  def test_configure
    d = create_driver CONFIG
    assert_equal "http://127.0.0.1:#{self.class.port}/api/", d.instance.endpoint_url
    assert_equal :form, d.instance.serializer
    assert_equal [503], d.instance.recoverable_status_codes

    d = create_driver CONFIG_JSON
    assert_equal "http://127.0.0.1:#{self.class.port}/api/", d.instance.endpoint_url
    assert_equal :json, d.instance.serializer
  end

  test 'warn that <format> is not used with bulk_request' do
    d = create_driver CONFIG + %[
      buffered true
      bulk_request true
      <format>
        @type single_value
      </format>
    ]
    assert_true d.logs.any? { |line| line.include?("<format> is not used with bulk_request true") }
  end

  test 'no warning about <format> with bulk_request and only timezone' do
    d = create_driver CONFIG + %[
      buffered true
      bulk_request true
      timezone +0900
    ]
    assert_false d.logs.any? { |line| line.include?("<format> is not used with bulk_request true") }
  end

  test 'warn that old style format is not used with bulk_request' do
    d = create_driver CONFIG + %[
      buffered true
      bulk_request true
      format single_value
    ]
    assert_true d.logs.any? { |line| line.include?("<format> is not used with bulk_request true") }
  end

  test 'no warning about <format> without bulk_request' do
    d = create_driver CONFIG + %[
      <format>
        @type single_value
      </format>
    ]
    assert_false d.logs.any? { |line| line.include?("<format> is not used with bulk_request true") }
  end

  test 'lack of tag in chunk_keys' do
    assert_raise_message(/'tag' in chunk_keys is required./) do
      create_driver(Fluent::Config::Element.new(
                      'ROOT', '', {
                        '@type' => 'http',
                        'endpoint_url' => "http://127.0.0.1:#{self.class.port}/api/",
                        'buffered' => true,
                      }, [
                        Fluent::Config::Element.new('buffer', 'mykey', {
                                                      'chunk_keys' => 'mykey'
                                                    }, [])
                      ]
                    ))
    end
  end

  def test_emit_form
    d = create_driver CONFIG
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => "\xe3\x81\x82".force_encoding("ascii-8bit") })
    end

    assert_equal 1, @posts.size
    record = @posts[0]

    assert_equal '50', record[:form]['field1']
    assert_equal '20', record[:form]['field2']
    assert_equal '10', record[:form]['field3']
    assert_equal '1', record[:form]['otherfield']
    assert_equal URI.encode_www_form_component("あ").upcase, record[:form]['binary'].upcase
    assert_nil record[:auth]

    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1 })
    end

    assert_equal 2, @posts.size
  end

  def test_emit_form_with_query_params
    d = create_driver CONFIG_QUERY_PARAM
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => "\xe3\x81\x82".force_encoding("ascii-8bit") })
    end

    assert_equal 1, @posts.size
    record = @posts[0]

    assert_equal '50', record[:form]['field1']
    assert_equal '20', record[:form]['field2']
    assert_equal '10', record[:form]['field3']
    assert_equal '1', record[:form]['otherfield']
    assert_equal URI.encode_www_form_component("あ").upcase, record[:form]['binary'].upcase
    assert_nil record[:auth]

    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1 })
    end

    assert_equal 2, @posts.size
  end

  def test_emit_form_with_custom_headers
    d = create_driver CONFIG + %[custom_headers {"key":"custom","token":"arbitrary"}]
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => "\xe3\x81\x82".force_encoding("ascii-8bit") })
    end

    assert_true @headers.has_key?("key")
    assert_equal "custom", @headers["key"]
    assert_true @headers.has_key?("token")
    assert_equal "arbitrary", @headers["token"]

    assert_equal 1, @posts.size
    record = @posts[0]

    assert_equal '50', record[:form]['field1']
    assert_equal '20', record[:form]['field2']
    assert_equal '10', record[:form]['field3']
    assert_equal '1', record[:form]['otherfield']
    assert_equal URI.encode_www_form_component("あ").upcase, record[:form]['binary'].upcase
    assert_nil record[:auth]

    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1 })
    end

    assert_equal 2, @posts.size
  end

  class BufferedEmitTest < self
    def test_emit_form
      d = create_driver CONFIG + %[buffered true]
      d.run(default_tag: 'test.metrics', shutdown: false) do
        d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => "\xe3\x81\x82".force_encoding("ascii-8bit") })
      end

      assert_equal 1, @posts.size
      record = @posts[0]

      assert_equal '50', record[:form]['field1']
      assert_equal '20', record[:form]['field2']
      assert_equal '10', record[:form]['field3']
      assert_equal '1', record[:form]['otherfield']
      assert_equal URI.encode_www_form_component("あ").upcase, record[:form]['binary'].upcase
      assert_nil record[:auth]

      d.run(default_tag: 'test.metrics', shutdown: false) do
        d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1 })
      end

      assert_equal 2, @posts.size
    end

    def test_emit_form_with_placeholders
      d = create_driver(Fluent::Config::Element.new(
                          'ROOT', '' ,
                          {"endpoint_url" => "${endpoint}",
                          "buffered" => true},
                          [Fluent::Config::Element.new('buffer', 'tag, endpoint', {"@type" => "memory"} ,[])]))

      d.run(default_tag: 'test.metrics', shutdown: false) do
        d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => "\xe3\x81\x82".force_encoding("ascii-8bit"), 'endpoint' => "http://127.0.0.1:#{self.class.port}/modified-api/" })
      end

      assert_equal 0, @posts.size # post into other URI
      assert_equal "${endpoint}", d.instance.endpoint_url
    end

    def test_emit_json_with_tag_placeholder_for_each_chunk
      d = create_driver CONFIG_JSON.sub("/api/", "/api/${tag}") + %[buffered true]
      d.run do
        d.feed('first', event_time, { 'field1' => 50 })
        d.feed('second', event_time, { 'field1' => 70 })
      end

      assert_equal ['/api/first', '/api/second'], @posts.map { |record| record[:path] }.sort
      assert_equal "http://127.0.0.1:#{self.class.port}/api/${tag}", d.instance.endpoint_url
    end

    def test_emit_x_ndjson_with_tag_placeholder_for_each_chunk
      d = create_driver CONFIG_JSON.sub("/api/", "/api/${tag}") + %[buffered true\nbulk_request true]
      d.run do
        d.feed('first', event_time, { 'field1' => 50 })
        d.feed('second', event_time, { 'field1' => 70 })
      end

      assert_equal ['/api/first', '/api/second'], @posts.map { |record| record[:path] }.sort
    end

    def test_emit_form_put
      d = create_driver CONFIG_PUT + %[buffered true]
      d.run(default_tag: 'test.metrics', shutdown: false) do
        d.feed({ 'field1' => 50 })
      end

      assert_equal 0, @posts.size
      assert_equal 1, @puts.size
      record = @puts[0]

      assert_equal '50', record[:form]['field1']
      assert_nil record[:auth]

      d.run(default_tag: 'test.metrics', shutdown: false) do
        d.feed({ 'field1' => 50 })
      end

      assert_equal 0, @posts.size
      assert_equal 2, @puts.size
    end

    def test_emit_json
      binary_string = "\xe3\x81\x82"
      d = create_driver CONFIG_JSON + %[buffered true]
      d.run(default_tag: 'test.metrics') do
        d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => binary_string })
      end

      assert_equal 1, @posts.size
      record = @posts[0]

      assert_equal 50, record[:json]['field1']
      assert_equal 20, record[:json]['field2']
      assert_equal 10, record[:json]['field3']
      assert_equal 1, record[:json]['otherfield']
      assert_equal binary_string, record[:json]['binary']
      assert_nil record[:auth]
    end

    def test_emit_json_with_compression
      binary_string = "\xe3\x81\x82"
      d = create_driver CONFIG_JSON + %[buffered true\ncompress_request true]
      d.run(default_tag: 'test.metrics') do
        d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => binary_string })
      end

      assert_equal 1, @posts.size
      record = @posts[0]

      assert_equal 50, record[:json]['field1']
      assert_equal 20, record[:json]['field2']
      assert_equal 10, record[:json]['field3']
      assert_equal 1, record[:json]['otherfield']
      assert_equal binary_string, record[:json]['binary']
      assert_nil record[:auth]
    end

    def test_emit_x_ndjson
      binary_string = "\xe3\x81\x82"
      d = create_driver CONFIG_JSON + %[buffered true\nbulk_request]
      d.run(default_tag: 'test.metrics') do
        d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => binary_string })
        d.feed({ 'field1' => 70, 'field2' => 30, 'field3' => 20, 'otherfield' => 2, 'binary' => binary_string })
      end

      assert_equal 1, @posts.size
      record = @posts[0]

      expected =[
        {
          "binary"     => "\u3042",
          "field1"     => 50,
          "field2"     => 20,
          "field3"     => 10,
          "otherfield" => 1
        },
        {
          "binary"     => "\u3042",
          "field1"     => 70,
          "field2"     => 30,
          "field3"     => 20,
          "otherfield" => 2
        }
      ]

      assert_equal expected, record[:x_ndjson]
      assert_nil record[:auth]
    end

    def test_emit_x_ndjson_with_compression
      binary_string = "\xe3\x81\x82"
      d = create_driver CONFIG_JSON + %[buffered true\nbulk_request true\ncompress_request true]
      d.run(default_tag: 'test.metrics') do
        d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => binary_string })
        d.feed({ 'field1' => 70, 'field2' => 30, 'field3' => 20, 'otherfield' => 2, 'binary' => binary_string })
      end

      assert_equal 1, @posts.size
      record = @posts[0]

      expected =[
        {
          "binary"     => "\u3042",
          "field1"     => 50,
          "field2"     => 20,
          "field3"     => 10,
          "otherfield" => 1
        },
        {
          "binary"     => "\u3042",
          "field1"     => 70,
          "field2"     => 30,
          "field3"     => 20,
          "otherfield" => 2
        }
      ]

      assert_equal expected, record[:x_ndjson]
      assert_nil record[:auth]
    end

    def test_emit_x_ndjson_with_compression_with_compressed_buffer
      binary_string = "\xe3\x81\x82"
      d = create_driver CONFIG_JSON + %[
        buffered true
        bulk_request true
        compress_request true
        <buffer>
          @type memory
          compress gzip
        </buffer>
      ]

      # Should not recompress
      dont_allow(Zlib::GzipWriter).new

      d.run(default_tag: 'test.metrics') do
        d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => binary_string })
        d.feed({ 'field1' => 70, 'field2' => 30, 'field3' => 20, 'otherfield' => 2, 'binary' => binary_string })
      end

      assert_equal 1, @posts.size
      record = @posts[0]

      expected =[
        {
          "binary"     => "\u3042",
          "field1"     => 50,
          "field2"     => 20,
          "field3"     => 10,
          "otherfield" => 1
        },
        {
          "binary"     => "\u3042",
          "field1"     => 70,
          "field2"     => 30,
          "field3"     => 20,
          "otherfield" => 2
        }
      ]

      assert_equal expected, record[:x_ndjson]
      assert_nil record[:auth]
    end

    def test_emit_json_with_compression_with_compressed_buffer
      d = create_driver CONFIG_JSON + %[
        buffered true
        compress_request true
        <buffer>
          @type memory
          compress gzip
        </buffer>
      ]
      d.run(default_tag: 'test.metrics') do
        d.feed({ 'field1' => 50 })
        d.feed({ 'field1' => 70 })
      end

      assert_equal 2, @posts.size
      assert_equal 'gzip', @headers['content-encoding']
      assert_equal [50, 70], @posts.map { |record| record[:json]['field1'] }
    end

    def test_emit_x_ndjson_without_compression_with_compressed_buffer
      d = create_driver CONFIG_JSON + %[
        buffered true
        bulk_request true
        <buffer>
          @type memory
          compress gzip
        </buffer>
      ]
      d.run(default_tag: 'test.metrics') do
        d.feed({ 'field1' => 50 })
        d.feed({ 'field1' => 70 })
      end

      assert_equal 1, @posts.size
      assert_nil @headers['content-encoding']
      assert_equal [{ 'field1' => 50 }, { 'field1' => 70 }], @posts[0][:x_ndjson]
    end
  end

  def test_emit_form_put
    d = create_driver CONFIG_PUT
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50 })
    end

    assert_equal 0, @posts.size
    assert_equal 1, @puts.size
    record = @puts[0]

    assert_equal '50', record[:form]['field1']
    assert_nil record[:auth]

    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50 })
    end

    assert_equal 0, @posts.size
    assert_equal 2, @puts.size
  end

  def test_emit_json
    binary_string = "\xe3\x81\x82"
    d = create_driver CONFIG_JSON
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => binary_string })
    end

    assert_equal 1, @posts.size
    record = @posts[0]

    assert_equal 50, record[:json]['field1']
    assert_equal 20, record[:json]['field2']
    assert_equal 10, record[:json]['field3']
    assert_equal 1, record[:json]['otherfield']
    assert_equal binary_string, record[:json]['binary']
    assert_nil record[:auth]
  end

  def test_emit_json_with_compression
    binary_string = "\xe3\x81\x82"
    d = create_driver CONFIG_JSON + %[compress_request true]
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1, 'binary' => binary_string })
    end

    assert_equal 1, @posts.size
    record = @posts[0]

    assert_equal 50, record[:json]['field1']
    assert_equal 20, record[:json]['field2']
    assert_equal 10, record[:json]['field3']
    assert_equal 1, record[:json]['otherfield']
    assert_equal binary_string, record[:json]['binary']
    assert_nil record[:auth]
  end

  data('without buffer' => '', 'with buffer' => 'buffered true')
  def test_emit_json_with_ascii_8bit_strings(extra_config)
    d = create_driver CONFIG_JSON + extra_config
    d.run(default_tag: 'test.metrics') do
      d.feed({ "message" => "日本語".b })
      d.feed({ "キー".b => [{ "nested" => "日本語".b }] })
      d.feed({ "message" => "a\xffb".b })
      d.feed({ "message" => "a\xffb" })
      d.feed({ "message" => "last" })
    end
    expected = [
      { "message" => "日本語" },
      { "キー" => [{ "nested" => "日本語" }] },
      { "message" => "a\u{fffd}b" },
      { "message" => "a\u{fffd}b" },
      { "message" => "last" },
    ]
    assert_equal(expected, @posts.map { |post| post[:json] })
  end

  def test_emit_json_with_non_utf8_encoding
    d = create_driver CONFIG_JSON
    d.run(default_tag: 'test.metrics') do
      d.feed({ "message" => "日本語".encode("Shift_JIS") })
      d.feed({ "message" => "\x81\xad".dup.force_encoding("Windows-31J") })
    end
    expected = [{ "message" => "日本語" }, { "message" => "\u{fffd}" }]
    assert_equal expected, @posts.map { |post| post[:json] }
  end

  def test_emit_json_with_too_deep_record
    d = create_driver CONFIG_JSON
    record = 10_000.times.inject("x") { |value, _| { "a" => value } }
    assert_raise(JSON::NestingError) do
      d.run(default_tag: 'test.metrics') do
        d.feed(record)
      end
    end
  end

  def test_emit_text
    binary_string = "\xe3\x81\x82"
    d = create_driver CONFIG_TEXT
    d.run(default_tag: 'test.metrics') do
      d.feed({ "message" => "hello" })
    end
    assert_equal 1, @posts.size
    record = @posts[0]
    assert_equal 'hello', record[:data]
    assert_nil record[:auth]
  end

  def test_emit_text_with_compression
    d = create_driver CONFIG_TEXT + %[compress_request true]
    d.run(default_tag: 'test.metrics') do
      d.feed({ "message" => "hello" })
    end
    assert_equal 1, @posts.size
    record = @posts[0]
    assert_equal 'hello', record[:data]
    assert_nil record[:auth]
  end

  def test_emit_text_with_format_section
    d = create_driver CONFIG_TEXT + %[
      <format>
        @type single_value
      </format>
    ]
    d.run(default_tag: 'test.metrics') do
      d.feed({ "message" => "hello" })
      d.feed({ "message" => "message from the app" })
    end
    assert_equal 2, @posts.size
    assert_equal "hello\n", @posts[0][:data]
    assert_equal "message from the app\n", @posts[1][:data]
  end

  def test_emit_json_with_format_section
    d = create_driver CONFIG_JSON + %[
      <format>
        @type json
      </format>
    ]
    d.run(default_tag: 'test.metrics') do
      d.feed({ "field1" => 50 })
    end
    assert_equal 1, @posts.size
    assert_equal({ "field1" => 50 }, @posts[0][:json])
  end

  def test_emit_json_with_non_json_format_section
    d = create_driver CONFIG_JSON + %[
      <format>
        @type single_value
      </format>
    ]
    d.run(default_tag: 'test.metrics') do
      d.feed({ "message" => "hello" })
      d.feed({ "message" => "42" })
    end
    assert_equal 2, @posts.size
    assert_equal "hello\n", @posts[0][:json]
    assert_equal "42\n", @posts[1][:json]
  end

  def test_emit_json_with_non_json_format_section_and_ascii_8bit_string
    d = create_driver CONFIG_JSON + %[
      <format>
        @type single_value
      </format>
    ]
    d.run(default_tag: 'test.metrics') do
      d.feed({ "message" => "日本語".b })
    end
    assert_equal ["日本語\n"], @posts.map { |post| post[:json] }
  end

  data('without compression' => '', 'with compression' => 'compress_request true')
  def test_emit_x_ndjson_without_buffer(extra_config)
    d = create_driver CONFIG_JSON + %[bulk_request true\n#{extra_config}]
    d.run(default_tag: 'test.metrics') do
      d.feed({ "field1" => 50 })
      d.feed({ "field1" => 70 })
    end
    assert_equal([[{ "field1" => 50 }], [{ "field1" => 70 }]], @posts.map { |post| post[:x_ndjson] })
    assert_equal(extra_config.empty? ? nil : 'gzip', @headers['content-encoding'])
  end

  def test_emit_raw
    binary_string = "\xe3\x81\x82"
    d = create_driver CONFIG_RAW + %[format msgpack]
    d.run(default_tag: 'test.metrics') do
      d.feed({ "message" => "hello" })
    end
    assert_equal 1, @posts.size
    record = @posts[0]
    assert_equal ({ "message" => "hello" }).to_msgpack, record[:data]
    assert_nil record[:auth]
  end

  def test_emit_raw_with_compression
    binary_string = "\xe3\x81\x82"
    d = create_driver CONFIG_RAW + %[format msgpack\ncompress_request true]
    d.run(default_tag: 'test.metrics') do
      d.feed({ "message" => "hello" })
    end
    assert_equal 1, @posts.size
    record = @posts[0]
    assert_equal ({ "message" => "hello" }).to_msgpack, record[:data].force_encoding("ascii-8bit")
    assert_nil record[:auth]
  end

  def test_http_error_is_raised
    d = create_driver CONFIG_HTTP_ERROR
    assert_raise Errno::ECONNREFUSED do
      d.run(default_tag: 'test.metrics') do
        d.feed({ 'field1' => 50 })
      end
    end
  end

  def with_proxy_env(env)
    keys = %w(HTTPS_PROXY HTTP_PROXY http_proxy https_proxy NO_PROXY no_proxy REQUEST_METHOD CGI_HTTP_PROXY)
    saved = keys.to_h { |k| [k, ENV[k]] }
    keys.each { |k| ENV.delete(k) }
    env.each { |k, v| ENV[k] = v }
    yield
  ensure
    saved.each { |k, v| ENV[k] = v }
  end

  data(
    'host' => '127.0.0.1',
    'host and port' => "localhost,127.0.0.1:#{port}",
    'cidr' => '127.0.0.0/8',
    'wildcard' => '*',
    'lowercase variable' => nil,
  )
  def test_emit_json_bypasses_proxy_for_no_proxy_hosts(no_proxy)
    env = { 'HTTP_PROXY' => "http://127.0.0.1:#{self.class.port - 1}" }
    if no_proxy
      env['NO_PROXY'] = no_proxy
    else
      env['no_proxy'] = '127.0.0.1'
    end

    with_proxy_env(env) do
      d = create_driver CONFIG_JSON
      d.run(default_tag: 'test.metrics') do
        d.feed({ 'field1' => 50 })
      end
    end

    assert_equal 1, @posts.size
    assert_equal 50, @posts[0][:json]['field1']
  end

  def test_emit_json_uses_proxy_for_other_hosts
    env = { 'HTTP_PROXY' => "http://127.0.0.1:#{self.class.port - 1}", 'NO_PROXY' => "example.com,127.0.0.1:#{self.class.port + 1}" }
    with_proxy_env(env) do
      d = create_driver CONFIG_JSON
      assert_raise Errno::ECONNREFUSED do
        d.run(default_tag: 'test.metrics') do
          d.feed({ 'field1' => 50 })
        end
      end
    end

    assert_equal 0, @requests
  end

  data(
    'encoded credentials' => ['alice%40corp:p%40ss%3A+1', 'alice@corp:p@ss:+1'],
    'plain credentials' => ['alice:secret', 'alice:secret'],
    'user name only' => ['alice%40corp', 'alice@corp:'],
    'no credentials' => [nil, nil],
  )
  def test_emit_json_decodes_proxy_credentials(data)
    userinfo, expected = data
    proxy = TCPServer.new("127.0.0.1", 0)
    headers = []
    thread = Thread.new do
      client = proxy.accept
      while (line = client.gets) && line != "\r\n"
        headers << line.chomp
      end
      client.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      client.close
    end
    env = { "HTTP_PROXY" => "http://#{userinfo && "#{userinfo}@"}127.0.0.1:#{proxy.addr[1]}" }
    with_proxy_env(env) do
      d = create_driver %[
        endpoint_url http://example.com/api/
        serializer json
      ]
      d.run(default_tag: "test.metrics") do
        d.feed({ "field1" => 50 })
      end
    end
    thread.join(5)

    assert_equal "POST http://example.com/api/ HTTP/1.1", headers.first
    authorization = headers.find { |h| h.downcase.start_with?("proxy-authorization:") }
    assert_equal expected, authorization && authorization.split(" ").last.unpack1("m")
  ensure
    proxy&.close
  end

  def test_emit_json_bypasses_env_proxy_for_wildcard
    env = { "http_proxy" => "http://127.0.0.1:#{self.class.port - 1}", "NO_PROXY" => "*" }
    with_proxy_env(env) do
      d = create_driver CONFIG_JSON
      mock.proxy(Net::HTTP).start("127.0.0.1", self.class.port, nil, use_ssl: false)
      d.run(default_tag: "test.metrics") do
        d.feed({ "field1" => 50 })
      end
    end

    assert_equal 1, @posts.size
  end

  def test_emit_json_bypasses_proxy_for_ipv6_endpoint
    env = { "http_proxy" => "http://127.0.0.1:#{self.class.port - 1}", "NO_PROXY" => "::1" }
    with_proxy_env(env) do
      d = create_driver %[
        endpoint_url http://[::1]:#{self.class.port}/api/
        serializer json
      ]
      mock(Net::HTTP).start("::1", self.class.port, nil, use_ssl: false) { Net::HTTPOK.new("1.1", "200", "OK") }
      d.run(default_tag: "test.metrics") do
        d.feed({ "field1" => 50 })
      end
    end
  end

  def test_emit_json_ipv6_endpoint_without_proxy
    with_proxy_env({}) do
      d = create_driver %[
        endpoint_url http://[::1]:#{self.class.port}/api/
        serializer json
      ]
      mock(Net::HTTP).start("::1", self.class.port, use_ssl: false) { Net::HTTPOK.new("1.1", "200", "OK") }
      d.run(default_tag: "test.metrics") do
        d.feed({ "field1" => 50 })
      end
    end
  end

  data(
    'underscore host' => ['my_service', 'http://my_service:9880/api/'],
    'empty host' => ['', 'http://:9880/api/'],
  )
  def test_emit_json_non_ipv6_host_without_proxy(data)
    host, endpoint_url = data
    with_proxy_env({}) do
      d = create_driver %[
        endpoint_url #{endpoint_url}
        serializer json
      ]
      mock(Net::HTTP).start(host, 9880, use_ssl: false) { Net::HTTPOK.new("1.1", "200", "OK") }
      d.run(default_tag: "test.metrics") do
        d.feed({ "field1" => 50 })
      end
    end
  end

  def test_emit_json_keeps_brackets_in_connect_for_cgi_http_proxy
    proxy = TCPServer.new("127.0.0.1", 0)
    request_line = nil
    thread = Thread.new do
      client = proxy.accept
      request_line = client.gets
      client.write("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
      client.close
    end
    env = { "REQUEST_METHOD" => "POST", "CGI_HTTP_PROXY" => "http://127.0.0.1:#{proxy.addr[1]}" }
    with_proxy_env(env) do
      d = create_driver %[
        endpoint_url https://[2001:db8::1]:9880/api/
        serializer json
        raise_on_error false
      ]
      d.run(default_tag: "test.metrics") do
        d.feed({ "field1" => 50 })
      end
    end
    thread.join(5)

    assert_equal "CONNECT [2001:db8::1]:9880 HTTP/1.1\r\n", request_line
  ensure
    proxy&.close
  end

  data(
    'IPv4 endpoint, IPv6 loopback entry' => [false, 'localhost,127.0.0.1,::1', 'http://10.0.0.1:9880/'],
    'IPv4 endpoint, IPv6 CIDR entry' => [false, 'fd00:10:244::/48', 'http://10.0.0.244:9880/'],
    'IPv6 loopback' => [true, '::1', 'http://[::1]:9880/'],
    'IPv6 CIDR' => [true, 'fd00::/8', 'http://[fd00::5]:9880/'],
    'IPv6 CIDR, other address' => [false, 'fd00::/8', 'http://[fe80::5]:9880/'],
    'bracketed IPv6 with port' => [true, '[::1]:9880', 'http://[::1]:9880/'],
    'bracketed IPv6 with other port' => [false, '[::1]:9881', 'http://[::1]:9880/'],
    'IPv4 CIDR' => [true, 'example.com, 10.0.0.0/8', 'http://10.1.2.3:9880/'],
    'IPv4 CIDR, IPv6 endpoint' => [false, '0.0.0.0/0', 'http://[::1]:9880/'],
    'IP entry, host name endpoint' => [false, '10.0.0.0/8', 'http://app.test:9880/'],
    'host name' => [true, 'app.test', 'http://APP.test:9880/'],
    'subdomain of host name' => [true, 'test', 'http://app.test:9880/'],
    'domain suffix' => [true, '.svc.cluster.local', 'http://app.ns.svc.cluster.local:9880/'],
    'host name with port' => [true, 'app.test:9880', 'http://app.test:9880/'],
    'host name with other port' => [false, 'app.test:9881', 'http://app.test:9880/'],
    'partial label' => [false, 'pp.test', 'http://app.test:9880/'],
    'wildcard in a list' => [false, 'localhost,*', 'http://app.test:9880/'],
  )
  def test_no_proxy_matching(data)
    expected, no_proxy, url = data
    d = create_driver CONFIG_JSON
    with_proxy_env('NO_PROXY' => no_proxy) do
      assert_equal expected, d.instance.send(:no_proxy?, URI.parse(url))
    end
  end

  def test_no_proxy_skips_empty_variable
    d = create_driver CONFIG_JSON
    with_proxy_env('NO_PROXY' => '', 'no_proxy' => '127.0.0.1') do
      assert_true d.instance.send(:no_proxy?, URI.parse("http://127.0.0.1:#{self.class.port}/"))
    end
  end

  def test_no_proxy_ignores_invalid_bytes
    d = create_driver CONFIG_JSON
    with_proxy_env('no_proxy' => "m\xFCller.test,127.0.0.1".b) do
      assert_true d.instance.send(:no_proxy?, URI.parse("http://127.0.0.1:#{self.class.port}/"))
      assert_false d.instance.send(:no_proxy?, URI.parse("http://192.0.2.1/"))
    end
  end

  def test_http_error_is_suppressed_with_raise_on_error_false
    d = create_driver CONFIG_HTTP_ERROR_SUPPRESSED
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50 })
    end
    # drive asserts the next output chain is called;
    # so no exception means our plugin handled the error

    assert_equal 0, @requests
  end

  def test_rate_limiting
    d = create_driver CONFIG_RATE_LIMIT
    record = { :k => 1 }

    last_emit = _current_msec
    d.run(default_tag: 'test.metrics') do
      d.feed(record)
    end

    assert_equal 1, @posts.size

    d.run(default_tag: 'test.metrics') do
      d.feed({})
    end
    assert last_emit + RATE_LIMIT_MSEC > _current_msec, "Still under rate limiting interval"
    assert_equal 1, @posts.size

    wait_msec = 500
    sleep (last_emit + RATE_LIMIT_MSEC - _current_msec + wait_msec) * 0.001

    assert last_emit + RATE_LIMIT_MSEC < _current_msec, "No longer under rate limiting interval"
    d.run(default_tag: 'test.metrics') do
      d.feed(record)
    end
    assert_equal 2, @posts.size
  end

  def _current_msec
    Time.now.to_f * 1000
  end

  def test_auth
    @auth = true # enable authentication of dummy server

    d = create_driver(CONFIG)
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1 })
    end # failed in background, and output warn log

    assert_equal 0, @posts.size
    assert_equal 1, @prohibited

    d = create_driver(CONFIG + %[
      authentication basic
      username alice
      password wrong_password
    ])
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1 })
    end # failed in background, and output warn log

    assert_equal 0, @posts.size
    assert_equal 2, @prohibited

    d = create_driver(CONFIG + %[
      authentication basic
      username alice
      password secret!
    ])
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1 })
    end # failed in background, and output warn log

    assert_equal 1, @posts.size
    assert_equal 2, @prohibited

    require 'base64'
    d = create_driver(CONFIG + %[
      authentication bearer
      token #{Base64.encode64('secret token!')}
    ])
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1 })
    end # failed in background, and output warn log

    assert_equal 2, @posts.size
    assert_equal 2, @prohibited

    d = create_driver(CONFIG + %[
      authentication jwt
      token eyJhbGciOiJIUzI1NiJ9.eyJpc3MiOiJIb2dlIFB1Ymxpc2hlciIsInN1YiI6IkhvZ2UgVXNlciJ9.V2NL7YgCWNt5d3vTXFrcRLpRImO2cU2JZ4mQglqw3rE
    ])
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50, 'field2' => 20, 'field3' => 10, 'otherfield' => 1 })
    end # failed in background, and output warn log

    assert_equal 3, @posts.size
    assert_equal 2, @prohibited
  end

  class CustomFormatterTest < self
    def test_new_config
      config = Fluent::Config::Element.new(
        'ROOT', '',
        {"@type" => "http",
         "endpoint_url" => "http://127.0.0.1:#{self.class.port}/api/",
         "serializer" => "json"}, [
          Fluent::Config::Element.new('format', '', {
                                        "@type" => "test"
                                      }, [])
        ])
      d = create_driver config
      payload = {"field" => 1}
      d.run(default_tag: 'test.metrics') do
        d.feed(payload)
      end

      record = @posts[0]
      expected = {"wrapped" => true, "record" => payload}
      assert_equal expected, record[:json]
    end

    def test_legacy_config
      config = %[
        endpoint_url http://127.0.0.1:#{self.class.port}/api/
        serializer json
        format test
      ]

      d = create_driver config
      payload = {"field" => 1}
      d.run(default_tag: 'test.metrics') do
        d.feed(payload)
      end

      record = @posts[0]
      expected = {"wrapped" => true, "record" => payload}
      assert_equal expected, record[:json]
    end
  end
end

class HTTPSOutputTest < HTTPOutputTestBase
  def self.port
    5127
  end

  def self.server_config
    config = super
    config[:SSLEnable] = true
    config[:SSLCertName] = [["CN", WEBrick::Utils::getservername]]
    config
  end

  def self.test_http_client
    super(
      use_ssl: true,
      verify_mode: OpenSSL::SSL::VERIFY_NONE,
    )
  end

  def test_configure
    test_uri = URI.parse("https://127.0.0.1/")

    ssl_config = %[
    endpoint_url https://127.0.0.1:#{self.class.port}/api/
    ]
    d = create_driver ssl_config
    expected_endpoint_url = "https://127.0.0.1:#{self.class.port}/api/"
    assert_equal expected_endpoint_url, d.instance.endpoint_url
    http_opts = d.instance.http_opts(test_uri)
    assert_equal true, http_opts[:use_ssl]
    assert_equal OpenSSL::SSL::VERIFY_PEER, http_opts[:verify_mode]

    no_verify_config = %[
    endpoint_url https://127.0.0.1:#{self.class.port}/api/
    ssl_no_verify true
    ]
    d = create_driver no_verify_config
    http_opts = d.instance.http_opts(test_uri)
    assert_equal true, http_opts[:use_ssl]
    assert_equal OpenSSL::SSL::VERIFY_NONE, http_opts[:verify_mode]

    cacert_file_config = %[
    endpoint_url https://127.0.0.1:#{self.class.port}/api/
    ssl_no_verify true
    cacert_file /tmp/ssl.cert
    ]
    d = create_driver cacert_file_config
    FileUtils::touch '/tmp/ssl.cert'
    http_opts = d.instance.http_opts(test_uri)
    assert_equal true, http_opts[:use_ssl]
    assert_equal OpenSSL::SSL::VERIFY_NONE, http_opts[:verify_mode]
    assert_equal true, File.file?('/tmp/ssl.cert')
    puts http_opts
    assert_equal File.join('/tmp/ssl.cert'), http_opts[:ca_file]
  end

  def test_emit_form_ssl
    config = %[
    endpoint_url https://127.0.0.1:#{self.class.port}/api/
    ssl_no_verify true
    ]
    d = create_driver config
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50 })
    end

    assert_equal 1, @posts.size
    record = @posts[0]

    assert_equal '50', record[:form]['field1']
  end

  def test_emit_form_ssl_ca
    config = %[
    endpoint_url https://127.0.0.1:#{self.class.port}/api/
    ssl_no_verify true
    cacert_file /tmp/ssl.cert
    ]
    cert, _ = WEBrick::Utils.create_self_signed_cert(2048, [["CN", "localhost"]], "Generated Test Cert")
    File.write('/tmp/ssl.cert', cert.to_pem)
    d = create_driver config
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50 })
    end

    assert_equal 1, @posts.size
    record = @posts[0]

    assert_equal '50', record[:form]['field1']
  end
end

class HTTPSClientCertChainOutputTest < HTTPOutputTestBase
  def self.port
    5128
  end

  def self.issue_cert(subject, key, issuer_cert, issuer_key, ca:)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = rand(1 << 64)
    cert.subject = OpenSSL::X509::Name.parse(subject)
    cert.issuer = issuer_cert ? issuer_cert.subject : cert.subject
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = cert
    ef.issuer_certificate = issuer_cert || cert
    cert.add_extension(ef.create_extension("basicConstraints", ca ? "CA:TRUE" : "CA:FALSE", true))
    cert.add_extension(ef.create_extension("keyUsage", ca ? "keyCertSign,cRLSign" : "digitalSignature", true))
    cert.sign(issuer_key || key, OpenSSL::Digest::SHA256.new)
    cert
  end

  # Root CA -> intermediate CA -> client certificate. The server only trusts the root,
  # so the client has to send the intermediate along with its own certificate.
  def self.build_pki
    begin
      dir = Dir.mktmpdir
      root_key = OpenSSL::PKey::RSA.new(2048)
      root = issue_cert("/CN=test root", root_key, nil, nil, ca: true)
      inter_key = OpenSSL::PKey::RSA.new(2048)
      inter = issue_cert("/CN=test intermediate", inter_key, root, root_key, ca: true)
      client_key = OpenSSL::PKey::RSA.new(2048)
      client = issue_cert("/CN=test client", client_key, inter, inter_key, ca: false)
      paths = {
        root: File.join(dir, "root.crt"),
        chain: File.join(dir, "client_chain.crt"),
        key: File.join(dir, "client.key"),
      }
      File.write(paths[:root], root.to_pem)
      File.write(paths[:chain], client.to_pem + inter.to_pem)
      File.write(paths[:key], client_key.to_pem)
      { dir: dir, paths: paths, client: client, inter: inter, client_key: client_key }
    end
  end

  # Built once up front: the server and the readiness check of setup run in
  # different threads and must use the same certificates.
  def self.startup
    @pki = build_pki
  end

  def self.shutdown
    FileUtils.rm_rf(@pki[:dir]) if @pki
  end

  def self.pki
    @pki
  end

  def self.server_config
    config = super
    config[:SSLEnable] = true
    config[:SSLCertName] = [["CN", WEBrick::Utils::getservername]]
    config[:SSLVerifyClient] = OpenSSL::SSL::VERIFY_PEER | OpenSSL::SSL::VERIFY_FAIL_IF_NO_PEER_CERT
    config[:SSLCACertificateFile] = pki[:paths][:root]
    config
  end

  def self.test_http_client
    super(
      use_ssl: true,
      verify_mode: OpenSSL::SSL::VERIFY_NONE,
      cert: pki[:client],
      key: pki[:client_key],
      extra_chain_cert: [pki[:inter]],
    )
  end

  def config
    %[
    endpoint_url https://127.0.0.1:#{self.class.port}/api/
    ssl_no_verify true
    client_cert_path #{self.class.pki[:paths][:chain]}
    private_key_path #{self.class.pki[:paths][:key]}
    ]
  end

  def test_http_opts_with_client_cert_chain
    d = create_driver config
    http_opts = d.instance.http_opts(URI.parse("https://127.0.0.1/"))
    assert_equal self.class.pki[:client].to_der, http_opts[:cert].to_der
    assert_equal [self.class.pki[:inter].to_der], http_opts[:extra_chain_cert].map(&:to_der)
  end

  def test_emit_form_with_client_cert_chain
    d = create_driver config
    d.run(default_tag: 'test.metrics') do
      d.feed({ 'field1' => 50 })
    end

    assert_equal 1, @posts.size
    assert_equal '50', @posts[0][:form]['field1']
  end
end
