# frozen_string_literal: true

require "helper"

require "fluent/plugin/in_opentelemetry"
require "fluent/plugin/opentelemetry/response"
require "fluent/test/driver/input"

if defined?(GRPC)
  require "opentelemetry/proto/collector/logs/v1/logs_service_services_pb"
  require "opentelemetry/proto/collector/metrics/v1/metrics_service_services_pb"
  require "opentelemetry/proto/collector/trace/v1/trace_service_services_pb"

  class Fluent::Plugin::OpentelemetryInputGrpcTest < Test::Unit::TestCase
    class ServiceStub
      class Logs
        def initialize(host, creds, **kw)
          @stub = Opentelemetry::Proto::Collector::Logs::V1::LogsService::Stub.new(host, creds, **kw)
        end

        def export(json)
          message = Opentelemetry::Proto::Collector::Logs::V1::ExportLogsServiceRequest.decode_json(json)
          @stub.export(message)
        end
      end

      class Metrics
        def initialize(host, creds, **kw)
          @stub = Opentelemetry::Proto::Collector::Metrics::V1::MetricsService::Stub.new(host, creds, **kw)
        end

        def export(json)
          message = Opentelemetry::Proto::Collector::Metrics::V1::ExportMetricsServiceRequest.decode_json(json)
          @stub.export(message)
        end
      end

      class Traces
        def initialize(host, creds, **kw)
          @stub = Opentelemetry::Proto::Collector::Trace::V1::TraceService::Stub.new(host, creds, **kw)
        end

        def export(json)
          message = Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest.decode_json(json)
          @stub.export(message)
        end
      end
    end

    def setup
      Fluent::Test.setup

      @port = unused_tcp_port

      # Enable mock_process_clock for freezing Fluent::EventTime
      Timecop.mock_process_clock = true
      Timecop.freeze(Time.parse("2025-01-01 00:00:00 UTC"))
      @event_time = Fluent::EventTime.now
    end

    def teardown
      Timecop.mock_process_clock = false
      Timecop.return
    end

    def create_driver(conf = config)
      Fluent::Test::Driver::Input.new(Fluent::Plugin::OpentelemetryInput).configure(conf)
    end

    def config
      <<~CONFIG
        tag opentelemetry.test
        <grpc>
          bind 127.0.0.1
          port #{@port}
        </grpc>
      CONFIG
    end

    data("metrics" => {
           request_data: TestData::JSON::METRICS,
           record_type: Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS,
           record_data: TestData::JSON::METRICS
         },
         "traces" => {
           request_data: TestData::JSON::TRACES,
           record_type: Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES,
           record_data: TestData::JSON::TRACES
         },
         "logs" => {
           request_data: TestData::JSON::LOGS,
           record_type: Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS,
           record_data: TestData::JSON::LOGS
         },
         "metrics with empty request" => {
           request_data: "{}",
           record_type: Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS,
           record_data: "{}"
         },
         "traces with empty request" => {
           request_data: "{}",
           record_type: Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES,
           record_data: "{}"
         },
         "logs with empty request" => {
           request_data: "{}",
           record_type: Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS,
           record_data: "{}"
         })
    def test_receive(data)
      d = create_driver
      d.run(expect_records: 1) do
        post_grpc(data[:record_type], data[:request_data])
      end

      expected_events = [["opentelemetry.test", @event_time, { "type" => data[:record_type], "message" => data[:record_data] }]]
      assert_equal(expected_events, d.events)
    end

    def logs_with_body(size)
      JSON.generate({ resourceLogs: [{ scopeLogs: [{ logRecords: [{ body: { stringValue: "a" * size } }] }] }] })
    end

    def test_receive_message_larger_than_grpc_default_limit
      message = logs_with_body(5 * 1024 * 1024)

      d = create_driver
      d.run(expect_records: 1) do
        post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, message)
      end

      assert_equal([message], d.events.map { |_tag, _time, record| record["message"] })
    end

    data("negative" => "-1", "larger than int32" => "2g")
    def test_invalid_message_size_limit(limit)
      assert_raise(Fluent::ConfigError.new("message_size_limit must be between 0 and 2147483647 bytes")) do
        create_driver(<<~CONFIG)
          tag opentelemetry.test
          <grpc>
            bind 127.0.0.1
            port #{@port}
            message_size_limit #{limit}
          </grpc>
        CONFIG
      end
    end

    data("not compressed" => false, "compressed" => true)
    def test_reject_message_larger_than_message_size_limit(compress)
      d = create_driver(<<~CONFIG)
        tag opentelemetry.test
        <grpc>
          bind 127.0.0.1
          port #{@port}
          message_size_limit 1k
        </grpc>
      CONFIG
      d.run do
        assert_raise(GRPC::ResourceExhausted) do
          post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, logs_with_body(2000), compress: compress)
        end
      end

      assert_equal([], d.events)
      assert_match(/\[error\]: failed to process gRPC request .*larger than message_size_limit/, d.logs.join)
    end

    def test_process_more_requests_than_grpc_default_at_the_same_time
      entered = Queue.new
      release = Queue.new

      d = create_driver
      d.run do
        stub(d.instance.router).emit do
          entered.push(true)
          release.pop
        end

        clients = Array.new(31) { Thread.new { post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS) } }
        begin
          31.times { assert_true(entered.pop(timeout: 10)) }
        ensure
          release.close
          clients.each(&:join)
        end
      end
    end

    def test_reject_request_when_all_threads_are_busy
      entered = Queue.new
      release = Queue.new

      d = create_driver(<<~CONFIG)
        tag opentelemetry.test
        <grpc>
          bind 127.0.0.1
          port #{@port}
          thread_pool_size 1
        </grpc>
      CONFIG
      d.run do
        stub(d.instance.router).emit do
          entered.push(true)
          release.pop
        end

        client = Thread.new { post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS) }
        begin
          assert_true(entered.pop(timeout: 10))
          rejected = Thread.new do
            Thread.current.report_on_exception = false
            post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS)
          end
          assert_raise(GRPC::ResourceExhausted) { rejected.join(10) }
        ensure
          release.close
          client.join
        end
      end
    end

    data("zero" => 0, "negative" => -1)
    def test_invalid_thread_pool_size(size)
      assert_raise(Fluent::ConfigError.new("thread_pool_size must be 1 or more")) do
        create_driver(<<~CONFIG)
          tag opentelemetry.test
          <grpc>
            bind 127.0.0.1
            port #{@port}
            thread_pool_size #{size}
          </grpc>
        CONFIG
      end
    end

    def test_keepalive_setting
      server_args = nil
      original_new = GRPC::RpcServer.method(:new)
      stub(GRPC::RpcServer).new.with_any_args do |**options|
        server_args = options[:server_args]
        original_new.call(**options)
      end

      d = create_driver
      d.run(expect_records: 1) do
        post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS)
      end

      assert_equal(60_000, server_args["grpc.keepalive_time_ms"])
    end

    def test_receive_compressed_data
      d = create_driver
      d.run(expect_records: 1) do
        post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, TestData::JSON::METRICS, compress: true)
      end

      expected_events = [["opentelemetry.test", @event_time, { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, "message" => TestData::JSON::METRICS }]]
      assert_equal(expected_events, d.events)
    end

    data("buffer overflow" => [Fluent::Plugin::Buffer::BufferOverflowError, GRPC::Unavailable, "emit failed"],
         "other error" => [RuntimeError, GRPC::Unknown, "RuntimeError: emit failed"])
    def test_error_while_emitting((raised, returned, details))
      d = create_driver
      d.run do
        stub(d.instance.router).emit { raise raised, "emit failed" }

        error = assert_raise(returned) do
          post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS)
        end
        assert_equal(details, error.details)
      end

      assert_match(/\[error\]: failed to process gRPC request method="\S+::Logs#export" error_class=#{raised} error="emit failed"/, d.logs.join)
    end

    sub_test_case "TLS" do
      def tls_config(client_cert_auth: false)
        <<~CONFIG
          tag opentelemetry.test
          <grpc>
            bind 127.0.0.1
            port #{@port}
          </grpc>
          <transport tls>
            ca_path #{cert_file_path('ca.crt')}
            cert_path #{cert_file_path('server.crt')}
            private_key_path #{cert_file_path('server.key')}
            client_cert_auth #{client_cert_auth}
          </transport>
        CONFIG
      end

      def server_verifying_credentials
        GRPC::Core::ChannelCredentials.new(File.read(cert_file_path("ca.crt")))
      end

      def client_certificate_credentials
        GRPC::Core::ChannelCredentials.new(File.read(cert_file_path("ca.crt")),
                                           File.read(cert_file_path("client.key")),
                                           File.read(cert_file_path("client.crt")))
      end

      def expected_events
        [["opentelemetry.test", @event_time, { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }]]
      end

      def test_receive_over_tls
        d = create_driver(tls_config)
        d.run(expect_records: 1) do
          post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS, credentials: server_verifying_credentials)
        end

        assert_equal(expected_events, d.events)
      end

      def test_receive_over_mutual_tls
        d = create_driver(tls_config(client_cert_auth: true))
        d.run(expect_records: 1) do
          post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS, credentials: client_certificate_credentials)
        end

        assert_equal(expected_events, d.events)
      end

      def test_reject_plaintext_client
        d = create_driver(tls_config)

        d.run(expect_records: 1, timeout: 20) do
          post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS, credentials: server_verifying_credentials)

          assert_raise_kind_of(GRPC::BadStatus) do
            post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS)
          end
        end

        assert_equal(expected_events, d.events)
      end

      def test_reject_client_without_certificate
        d = create_driver(tls_config(client_cert_auth: true))

        d.run(expect_records: 1, timeout: 20) do
          post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS, credentials: client_certificate_credentials)

          assert_raise_kind_of(GRPC::BadStatus) do
            post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS, credentials: server_verifying_credentials)
          end
        end

        assert_equal(expected_events, d.events)
      end

      def test_receive_over_tls_with_encrypted_private_key
        d = create_driver(<<~CONFIG)
          tag opentelemetry.test
          <grpc>
            bind 127.0.0.1
            port #{@port}
          </grpc>
          <transport tls>
            cert_path #{cert_file_path('server.crt')}
            private_key_path #{cert_file_path('server-encrypted.key')}
            private_key_passphrase fluentd
          </transport>
        CONFIG
        d.run(expect_records: 1) do
          post_grpc(Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS, credentials: server_verifying_credentials)
        end

        assert_equal(expected_events, d.events)
      end

      def test_encrypted_private_key_without_passphrase
        assert_raise(Fluent::ConfigError) do
          create_driver(<<~CONFIG).instance_start
            tag opentelemetry.test
            <grpc>
              bind 127.0.0.1
              port #{@port}
            </grpc>
            <transport tls>
              cert_path #{cert_file_path('server.crt')}
              private_key_path #{cert_file_path('server-encrypted.key')}
            </transport>
          CONFIG
        end
      end

      def test_unreadable_certificate
        assert_raise(Fluent::ConfigError) do
          create_driver(<<~CONFIG)
            tag opentelemetry.test
            <grpc>
              bind 127.0.0.1
              port #{@port}
            </grpc>
            <transport tls>
              cert_path #{cert_file_path('server.crt')}
              private_key_path #{cert_file_path('nonexistent.key')}
            </transport>
          CONFIG
        end
      end

      def test_certificate_is_required
        assert_raise(Fluent::ConfigError.new("<transport tls> cert_path and private_key_path are required when <grpc> is used")) do
          create_driver(<<~CONFIG)
            tag opentelemetry.test
            <grpc>
              bind 127.0.0.1
              port #{@port}
            </grpc>
            <transport tls>
              ca_path #{cert_file_path('ca.crt')}
            </transport>
          CONFIG
        end
      end

      def test_client_cert_auth_requires_ca_path
        assert_raise(Fluent::ConfigError.new("<transport tls> client_cert_auth requires ca_path when <grpc> is used")) do
          create_driver(<<~CONFIG)
            tag opentelemetry.test
            <grpc>
              bind 127.0.0.1
              port #{@port}
            </grpc>
            <transport tls>
              cert_path #{cert_file_path('server.crt')}
              private_key_path #{cert_file_path('server.key')}
              client_cert_auth true
            </transport>
          CONFIG
        end
      end
    end

    def post_grpc(type, json_data, compress: false, credentials: :this_channel_is_insecure)
      channel_args = compress ? GRPC::Core::CompressionOptions.new({ default_algorithm: :gzip }).to_channel_arg_hash : {}
      service =
        case type
        when Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS
          ServiceStub::Logs.new("127.0.0.1:#{@port}", credentials, channel_args: channel_args)
        when Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS
          ServiceStub::Metrics.new("127.0.0.1:#{@port}", credentials, channel_args: channel_args)
        when Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES
          ServiceStub::Traces.new("127.0.0.1:#{@port}", credentials, channel_args: channel_args)
        end

      service.export(json_data)
    end
  end
end
