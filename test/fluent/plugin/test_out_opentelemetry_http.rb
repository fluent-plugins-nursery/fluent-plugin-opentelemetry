# frozen_string_literal: true

require "helper"

require "fluent/plugin/out_opentelemetry"
require "fluent/test/driver/output"

require "webrick"
require "webrick/https"

class Fluent::Plugin::OpentelemetryOutputHttpTest < Test::Unit::TestCase
  ServerRequest = Struct.new(:request_method, :path, :header, :body)

  DEFAULT_LOGGER = ::WEBrick::Log.new($stdout, ::WEBrick::BasicLog::FATAL)

  def server_request
    @@server_request
  end

  def server_requests
    @@server_requests
  end

  def server_response_code(code)
    @@server_response_code = code
  end

  def server_config
    config = { BindAddress: "127.0.0.1", Port: @port }
    # Suppress webrick logs
    config[:Logger] = DEFAULT_LOGGER
    config[:AccessLog] = []
    config
  end

  def self_signed_server_config(config)
    config[:Port] = @port.to_s
    config[:SSLEnable] = true
    # WEBrick supports self-generated self-signed certificate
    config[:SSLCertName] = [["CN", WEBrick::Utils.getservername]]
    config
  end

  def ca_signed_server_config(config)
    config[:Port] = @port.to_s
    config[:SSLEnable] = true
    config[:SSLCertificate] = OpenSSL::X509::Certificate.new(File.read(cert_file_path("server.crt")))
    config[:SSLPrivateKey] = OpenSSL::PKey.read(File.read(cert_file_path("server.key")))
    config
  end

  def run_http_server
    server = ::WEBrick::HTTPServer.new(server_config)
    server.mount_proc("/v1/metrics") do |req, res|
      @@server_request = ServerRequest.new(req.request_method.dup, req.path.dup, req.header.dup, req.body.dup)
      @@server_requests << @@server_request
      res.status = @@server_response_code
    end
    server.mount_proc("/v1/traces") do |req, res|
      @@server_request = ServerRequest.new(req.request_method.dup, req.path.dup, req.header.dup, req.body.dup)
      @@server_requests << @@server_request
      res.status = @@server_response_code
    end
    server.mount_proc("/v1/logs") do |req, res|
      @@server_request = ServerRequest.new(req.request_method.dup, req.path.dup, req.header.dup, req.body.dup)
      @@server_requests << @@server_request
      res.status = @@server_response_code
    end
    server.start
  ensure
    begin
      server.shutdown
    rescue StandardError
      nil
    end
  end

  def setup
    Fluent::Test.setup

    @port = unused_tcp_port

    @@server_requests = []
    @@server_request = nil
    @@server_response_code = 200
    @@http_server_thread = Thread.new do
      run_http_server
    end
  end

  def teardown
    @@http_server_thread.kill
    @@http_server_thread = nil
  end

  def create_driver(conf = config)
    Fluent::Test::Driver::Output.new(Fluent::Plugin::OpentelemetryOutput).configure(conf)
  end

  sub_test_case "HTTP" do
    def config
      <<~CONFIG
        <http>
          endpoint "http://127.0.0.1:#{@port}"
        </http>
      CONFIG
    end

    def test_send_logs
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal("/v1/logs", server_request.path)
      assert_equal("POST", server_request.request_method)
      assert_equal(["application/x-protobuf"], server_request.header["content-type"])
      assert_equal(TestData::ProtocolBuffers::LOGS, server_request.body)
      assert_equal([], d.logs.grep(/\[warn\]/))
    end

    def test_send_logs_with_invalid_record_in_same_chunk
      d = create_driver
      d.run(default_tag: "opentelemetry.test", shutdown: false) do
        d.feed({ "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => "{}" })
        d.feed({ "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS })
      end

      assert_equal(1, server_requests.size)
      assert_equal("/v1/logs", server_request.path)
      assert_equal(TestData::ProtocolBuffers::LOGS, server_request.body)
      assert_include(d.instance.log.out.logs.join, "no resourceLogs=1")
    ensure
      d.instance_shutdown
    end

    def test_send_metrics
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, "message" => TestData::JSON::METRICS }

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal("/v1/metrics", server_request.path)
      assert_equal("POST", server_request.request_method)
      assert_equal(["application/x-protobuf"], server_request.header["content-type"])
      assert_equal(TestData::ProtocolBuffers::METRICS, server_request.body)
    end

    def test_send_traces
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES, "message" => TestData::JSON::TRACES }

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal("/v1/traces", server_request.path)
      assert_equal("POST", server_request.request_method)
      assert_equal(["application/x-protobuf"], server_request.header["content-type"])
      assert_equal(TestData::ProtocolBuffers::TRACES, server_request.body)
    end

    data("logs" => [Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS_CONTAINED_UNKNOWN_FIELD, TestData::ProtocolBuffers::LOGS],
         "metrics" => [Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, TestData::JSON::METRICS_CONTAINED_UNKNOWN_FIELD, TestData::ProtocolBuffers::METRICS],
         "traces" => [Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES, TestData::JSON::TRACES_CONTAINED_UNKNOWN_FIELD, TestData::ProtocolBuffers::TRACES])
    def test_send_message_contained_unknown_field((type, message, expected))
      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed({ "type" => type, "message" => message })
      end

      assert_equal(expected, server_request.body)
      assert_equal(1, d.logs.grep(/\[warn\]: ignored unknown fields or enum names, .* error="No such field: unknown_field"/).size)
    end

    def test_send_message_contained_unknown_enum_name
      message = JSON.parse(TestData::JSON::LOGS)
      message["resourceLogs"][0]["scopeLogs"][0]["logRecords"][0]["severityNumber"] = "INFO"

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed({ "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => JSON.generate(message) })
      end

      assert_equal(TestData::ProtocolBuffers::LOGS, server_request.body)
      assert_equal(1, d.logs.grep(/\[warn\]: ignored unknown fields or enum names, .* error="Unknown enumerator: 'INFO'"/).size)
    end

    def test_send_message_contained_non_ascii_unknown_field
      message = JSON.parse(TestData::JSON::LOGS)
      message["resourceLogs"][0]["未知@1:2: フィールド"] = 1

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed({ "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => JSON.generate(message) })
      end

      assert_equal(TestData::ProtocolBuffers::LOGS, server_request.body)
      # The logger uses inspect, and its result depends on the locale.
      assert_include(d.logs.join, "error=#{'No such field: 未知@1:2: フィールド'.inspect}")
    end

    def test_message_contained_value_of_wrong_type
      message = JSON.parse(TestData::JSON::LOGS)
      message["resourceLogs"][0]["scopeLogs"][0]["logRecords"][0]["severityNumber"] = {}
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => JSON.generate(message) }

      d = create_driver
      assert_raise(Fluent::UnrecoverableError) do
        d.instance.write([[Fluent::EventTime.now, event]])
      end
      assert_nil(server_request)
      assert_equal([], d.logs.grep(/\[warn\]/))
    end

    def test_send_compressed_message
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver(%[
        <http>
          endpoint "http://127.0.0.1:#{@port}"
          compress gzip
        </http>
      ])
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal("/v1/logs", server_request.path)
      assert_equal("POST", server_request.request_method)
      assert_equal(["application/x-protobuf"], server_request.header["content-type"])
      assert_equal(["gzip"], server_request.header["content-encoding"])
      assert_equal(TestData::ProtocolBuffers::LOGS, decompress(server_request.body).force_encoding(Encoding::ASCII_8BIT))
    end

    def test_server_returns_20x_status_code
      server_response_code(201)
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, "message" => TestData::JSON::METRICS }

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal("/v1/metrics", server_request.path)
      assert_equal("POST", server_request.request_method)
      assert_equal(["application/x-protobuf"], server_request.header["content-type"])
      assert_equal(TestData::ProtocolBuffers::METRICS, server_request.body)
    end

    def test_unrecoverable_error
      server_response_code(500)
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver
      d.run(default_tag: "opentelemetry.test", shutdown: false) do
        d.feed(event)
      end

      assert_match(%r{got unrecoverable error response from 'http://127.0.0.1:#{@port}/v1/logs', response code is 500},
                   d.instance.log.out.logs.join)

      d.instance_shutdown
    end

    def test_unrecoverable_error_400_status_code
      server_response_code(400)
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver(%[
        <http>
          endpoint "http://127.0.0.1:#{@port}"
          error_response_as_unrecoverable false
          retryable_response_codes [400]
        </http>
      ])
      d.run(default_tag: "opentelemetry.test", shutdown: false) do
        d.feed(event)
      end

      assert_match(%r{got unrecoverable error response from 'http://127.0.0.1:#{@port}/v1/logs', response code is 400},
                   d.instance.log.out.logs.join)

      d.instance_shutdown
    end

    def test_error_with_disabled_unrecoverable
      server_response_code(500)
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver(%[
        <http>
          endpoint "http://127.0.0.1:#{@port}"
          error_response_as_unrecoverable false
        </http>
      ])
      d.run(default_tag: "opentelemetry.test", shutdown: false) do
        d.feed(event)
      end

      assert_match(%r{got error response from 'http://127.0.0.1:#{@port}/v1/logs', response code is 500},
                   d.instance.log.out.logs.join)

      d.instance_shutdown
    end

    def test_write_with_retryable_response
      old_report_on_exception = Thread.report_on_exception
      Thread.report_on_exception = false # thread finished as invalid state since RetryableResponse raises.

      server_response_code(503)
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver(%[
        <http>
          endpoint "http://127.0.0.1:#{@port}"
          retryable_response_codes [503]
        </http>
      ])

      assert_raise(Fluent::Plugin::OpentelemetryOutput::RetryableResponse) do
        d.run(default_tag: "opentelemetry.test", shutdown: false) do
          d.feed(event)
        end
      end

      d.instance_shutdown
    ensure
      Thread.report_on_exception = old_report_on_exception
    end
  end

  sub_test_case "HTTPS" do
    def config
      <<~CONFIG
        <http>
          endpoint "https://127.0.0.1:#{@port}"
        </http>
        <transport tls>
          cert_path #{cert_file_path('ca.crt')}
          private_key_path #{cert_file_path('ca.key')}
          insecure true
        </transport>
      CONFIG
    end

    def server_config
      self_signed_server_config(super)
    end

    def test_https_send_logs
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal("/v1/logs", server_request.path)
      assert_equal("POST", server_request.request_method)
      assert_equal(["application/x-protobuf"], server_request.header["content-type"])
      assert_equal(TestData::ProtocolBuffers::LOGS, server_request.body)
    end
  end

  sub_test_case "HTTPS with ca_path" do
    def config
      <<~CONFIG
        <http>
          endpoint "https://127.0.0.1:#{@port}"
        </http>
        <transport tls>
          ca_path #{cert_file_path('ca.crt')}
          insecure true
        </transport>
      CONFIG
    end

    def server_config
      ca_signed_server_config(super)
    end

    def test_verify_server_certificate_with_ca_path
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal("/v1/logs", server_request.path)
      assert_equal(TestData::ProtocolBuffers::LOGS, server_request.body)
    end
  end

  sub_test_case "HTTPS with ca_path and client certificate" do
    def config
      <<~CONFIG
        <http>
          endpoint "https://127.0.0.1:#{@port}"
        </http>
        <transport tls>
          ca_path #{cert_file_path('ca.crt')}
          cert_path #{cert_file_path('client.crt')}
          private_key_path #{cert_file_path('client.key')}
        </transport>
      CONFIG
    end

    def server_config
      config = ca_signed_server_config(super)
      config[:SSLCACertificateFile] = cert_file_path("ca.crt")
      config[:SSLVerifyClient] = OpenSSL::SSL::VERIFY_PEER | OpenSSL::SSL::VERIFY_FAIL_IF_NO_PEER_CERT
      config
    end

    def test_verify_server_certificate_with_client_certificate
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal("/v1/logs", server_request.path)
      assert_equal(TestData::ProtocolBuffers::LOGS, server_request.body)
    end
  end

  sub_test_case "HTTPS with ca_path and untrusted server" do
    def config
      <<~CONFIG
        <http>
          endpoint "https://127.0.0.1:#{@port}"
        </http>
        <transport tls>
          ca_path #{cert_file_path('ca.crt')}
          insecure true
        </transport>
      CONFIG
    end

    def server_config
      self_signed_server_config(super)
    end

    def test_reject_server_certificate_not_signed_by_ca_path
      old_report_on_exception = Thread.report_on_exception
      Thread.report_on_exception = false

      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver
      error = assert_raise_kind_of(Excon::Error::Socket) do
        d.run(default_tag: "opentelemetry.test", shutdown: false) do
          d.feed(event)
        end
      end

      assert_include(error.message, "certificate verify failed")
      assert_equal(0, server_requests.size)
    ensure
      d&.instance_shutdown
      Thread.report_on_exception = old_report_on_exception
    end

    def test_insecure_skips_verification_without_transport_tls_argument
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver(<<~CONFIG)
        <http>
          endpoint "https://127.0.0.1:#{@port}"
        </http>
        <transport>
          ca_path #{cert_file_path('ca.crt')}
          insecure true
        </transport>
      CONFIG
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal("/v1/logs", server_request.path)
      assert_equal(TestData::ProtocolBuffers::LOGS, server_request.body)
    end
  end

  sub_test_case "Bulk Export (BatchProcessor)" do
    def config
      <<~CONFIG
        <http>
          endpoint "http://127.0.0.1:#{@port}"
        </http>
      CONFIG
    end

    def test_send_groups_records
      events = [
        { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS },
        { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS },
        { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, "message" => TestData::JSON::METRICS },
        { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, "message" => TestData::JSON::METRICS },
        { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, "message" => TestData::JSON::METRICS },
        { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES, "message" => TestData::JSON::TRACES },
        { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES, "message" => TestData::JSON::TRACES },
        { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES, "message" => TestData::JSON::TRACES },
        { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES, "message" => TestData::JSON::TRACES }
      ]

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        events.each do |event|
          d.feed(event)
        end
      end

      assert_equal(3, server_requests.size)
      request = Opentelemetry::Proto::Collector::Logs::V1::ExportLogsServiceRequest.decode(server_requests[0].body)
      assert_equal(2, request.resource_logs.size)
      request = Opentelemetry::Proto::Collector::Metrics::V1::ExportMetricsServiceRequest.decode(server_requests[1].body)
      assert_equal(3, request.resource_metrics.size)
      request = Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest.decode(server_requests[2].body)
      assert_equal(4, request.resource_spans.size)
    end

    def test_send_different_resource
      resource_a = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => JSON.parse(TestData::JSON::LOGS) }
      resource_b = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => JSON.parse(TestData::JSON::LOGS) }
      resource_a["message"]["resourceLogs"][0]["resource"]["attributes"] = [{
        "key" => "service.name",
        "value" => {
          "stringValue" => "fluentd forwarder"
        }
      }]
      resource_a["message"] = resource_a["message"].to_json

      resource_b["message"]["resourceLogs"][0]["resource"]["attributes"] = [{
        "key" => "service.name",
        "value" => {
          "stringValue" => "fluentd aggregator"
        }
      }]
      resource_b["message"] = resource_b["message"].to_json

      events = [resource_a, resource_b]

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        events.each do |event|
          d.feed(event)
        end
      end

      assert_equal(2, server_requests.size)
      request = Opentelemetry::Proto::Collector::Logs::V1::ExportLogsServiceRequest.decode(server_requests[0].body)
      assert_equal(1, request.resource_logs.size)
      request = Opentelemetry::Proto::Collector::Logs::V1::ExportLogsServiceRequest.decode(server_requests[1].body)
      assert_equal(1, request.resource_logs.size)
    end
  end

  def decompress(data)
    Zlib::GzipReader.new(StringIO.new(data)).read
  end
end
