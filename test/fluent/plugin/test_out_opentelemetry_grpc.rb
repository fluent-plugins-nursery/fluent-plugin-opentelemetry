# frozen_string_literal: true

require "helper"

require "fluent/plugin/opentelemetry/response"
require "fluent/plugin/out_opentelemetry"
require "fluent/test/driver/output"

if defined?(GRPC)
  require "google/protobuf/well_known_types"
  require "google/rpc/error_details_pb"
  require "google/rpc/status_pb"
  require "opentelemetry/proto/collector/logs/v1/logs_service_services_pb"
  require "opentelemetry/proto/collector/metrics/v1/metrics_service_services_pb"
  require "opentelemetry/proto/collector/trace/v1/trace_service_services_pb"

  class Fluent::Plugin::OpentelemetryOutputGrpcTest < Test::Unit::TestCase
    class LogService < Opentelemetry::Proto::Collector::Logs::V1::LogsService::Service
      attr_reader :received
      attr_accessor :sleep_to_response, :error

      def export(req, _call)
        @received = req
        raise @error if @error

        sleep(@sleep_to_response) if @sleep_to_response
        Fluent::Plugin::Opentelemetry::Response::Logs.build
      end
    end

    class MetricsService < Opentelemetry::Proto::Collector::Metrics::V1::MetricsService::Service
      attr_reader :received
      attr_accessor :sleep_to_response

      def export(req, _call)
        @received = req
        sleep(@sleep_to_response) if @sleep_to_response
        Fluent::Plugin::Opentelemetry::Response::Metrics.build
      end
    end

    class TraceService < Opentelemetry::Proto::Collector::Trace::V1::TraceService::Service
      attr_reader :received
      attr_accessor :sleep_to_response

      def export(req, _call)
        @received = req
        sleep(@sleep_to_response) if @sleep_to_response
        Fluent::Plugin::Opentelemetry::Response::Traces.build
      end
    end

    def server_credentials
      :this_port_is_insecure
    end

    def run_grpc_server
      @grpc_server = GRPC::RpcServer.new
      @grpc_server.add_http2_port("127.0.0.1:#{@port}", server_credentials)

      @log_service = LogService.new
      @grpc_server.handle(@log_service)

      @metrics_service = MetricsService.new
      @grpc_server.handle(@metrics_service)

      @trace_service = TraceService.new
      @grpc_server.handle(@trace_service)

      @grpc_server_thread_status << :started

      @grpc_server.run_till_terminated
    end

    def setup
      Fluent::Test.setup

      @port = unused_tcp_port

      @received_logs_record = nil
      @received_metrics_record = nil
      @received_traces_record = nil

      @grpc_server_thread_status = Queue.new
      @grpc_server_thread = Thread.new do
        run_grpc_server
      end

      # Wait to launch grpc server
      @grpc_server_thread_status.pop
    end

    def teardown
      @grpc_server.stop
      @grpc_server_thread.kill
      @grpc_server_thread = nil
    end

    def create_driver(conf = config)
      Fluent::Test::Driver::Output.new(Fluent::Plugin::OpentelemetryOutput).configure(conf)
    end

    def config
      <<~CONFIG
        <grpc>
          endpoint "127.0.0.1:#{@port}"
        </grpc>
      CONFIG
    end

    def test_send_logs
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal(TestData::JSON::LOGS, @log_service.received.to_json)
      assert_equal([], d.logs.grep(/\[warn\]/))
    end

    def test_send_metrics
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, "message" => TestData::JSON::METRICS }

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal(TestData::JSON::METRICS, @metrics_service.received.to_json)
    end

    def test_send_traces
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES, "message" => TestData::JSON::TRACES }

      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal(TestData::JSON::TRACES, @trace_service.received.to_json)
    end

    data("logs" => [Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, TestData::JSON::LOGS_CONTAINED_UNKNOWN_FIELD, TestData::JSON::LOGS],
         "metrics" => [Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, TestData::JSON::METRICS_CONTAINED_UNKNOWN_FIELD, TestData::JSON::METRICS],
         "traces" => [Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES, TestData::JSON::TRACES_CONTAINED_UNKNOWN_FIELD, TestData::JSON::TRACES])
    def test_send_message_contained_unknown_field((type, message, expected))
      d = create_driver
      d.run(default_tag: "opentelemetry.test") do
        d.feed({ "type" => type, "message" => message })
      end

      services = {
        Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS => @log_service,
        Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS => @metrics_service,
        Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES => @trace_service
      }
      assert_equal(expected, services[type].received.to_json)
      assert_equal(1, d.logs.grep(/\[warn\]: ignored unknown fields or enum names, .* error="No such field: unknown_field"/).size)
    end

    def test_send_compressed_message
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, "message" => TestData::JSON::METRICS }

      d = create_driver <<~CONFIG
        <grpc>
          endpoint "127.0.0.1:#{@port}"
          compress gzip
        </grpc>
      CONFIG

      d.run(default_tag: "opentelemetry.test") do
        d.feed(event)
      end

      assert_equal(TestData::JSON::METRICS, @metrics_service.received.to_json)
      assert_equal(:gzip, d.instance.grpc_config.compress)
    end

    def test_timeout_raise_deadline_exceeded
      event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS, "message" => TestData::JSON::METRICS }

      d = create_driver <<~CONFIG
        <grpc>
          endpoint "127.0.0.1:#{@port}"
          timeout 1s
        </grpc>
      CONFIG

      @metrics_service.sleep_to_response = 10

      assert_raise(GRPC::DeadlineExceeded) do
        d.run(default_tag: "opentelemetry.test", timeout: 10, shutdown: false) do
          d.feed(event)
        end
        sleep 0.5
      end
    ensure
      d.instance_shutdown
    end

    sub_test_case "error response" do
      def encode_status(detail)
        status = Google::Rpc::Status.new(
          code: GRPC::Core::StatusCodes::RESOURCE_EXHAUSTED,
          message: "error",
          details: [Google::Protobuf::Any.pack(detail)]
        )
        Google::Rpc::Status.encode(status)
      end

      def retry_info_status
        encode_status(Google::Rpc::RetryInfo.new(retry_delay: Google::Protobuf::Duration.new(seconds: 1)))
      end

      def config_with_retryable_status_codes(codes)
        <<~CONFIG
          <grpc>
            endpoint "127.0.0.1:#{@port}"
            retryable_status_codes #{codes}
          </grpc>
        CONFIG
      end

      def write_logs_with_error(error, conf = config)
        @log_service.error = error
        event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

        create_driver(conf).instance.write([[Fluent::EventTime.now, event]])
      end

      data(
        "CANCELLED" => GRPC::Cancelled,
        "DEADLINE_EXCEEDED" => GRPC::DeadlineExceeded,
        "ABORTED" => GRPC::Aborted,
        "OUT_OF_RANGE" => GRPC::OutOfRange,
        "UNAVAILABLE" => GRPC::Unavailable,
        "DATA_LOSS" => GRPC::DataLoss
      )
      def test_retryable_error(error_class)
        assert_raise(error_class) do
          write_logs_with_error(error_class.new("error"))
        end
      end

      data(
        "UNKNOWN" => GRPC::Unknown,
        "INVALID_ARGUMENT" => GRPC::InvalidArgument,
        "NOT_FOUND" => GRPC::NotFound,
        "ALREADY_EXISTS" => GRPC::AlreadyExists,
        "PERMISSION_DENIED" => GRPC::PermissionDenied,
        "UNAUTHENTICATED" => GRPC::Unauthenticated,
        "RESOURCE_EXHAUSTED" => GRPC::ResourceExhausted,
        "FAILED_PRECONDITION" => GRPC::FailedPrecondition,
        "UNIMPLEMENTED" => GRPC::Unimplemented,
        "INTERNAL" => GRPC::Internal
      )
      def test_unrecoverable_error(error_class)
        error = assert_raise(Fluent::UnrecoverableError) do
          write_logs_with_error(error_class.new("reason"))
        end
        assert_match(/got unrecoverable error response from '127.0.0.1:#{@port}', #{error_class}: .*reason/, error.message)
      end

      def test_retryable_error_with_long_message
        assert_raise(GRPC::Unavailable) do
          write_logs_with_error(GRPC::Unavailable.new("x" * 20_000))
        end
      end

      data("single trailer" => 1, "duplicated trailer" => 2)
      def test_resource_exhausted_with_retry_info_is_retryable(count)
        metadata = { "grpc-status-details-bin" => [retry_info_status] * count }

        assert_raise(GRPC::ResourceExhausted) do
          write_logs_with_error(GRPC::ResourceExhausted.new("error", metadata))
        end
      end

      def test_resource_exhausted_with_retry_info_after_broken_trailer
        metadata = { "grpc-status-details-bin" => ["broken", retry_info_status] }

        assert_raise(GRPC::ResourceExhausted) do
          write_logs_with_error(GRPC::ResourceExhausted.new("error", metadata))
        end
      end

      def test_resource_exhausted_with_broken_status_details
        assert_raise(Fluent::UnrecoverableError) do
          write_logs_with_error(GRPC::ResourceExhausted.new("error", { "grpc-status-details-bin" => "broken" }))
        end
      end

      def test_resource_exhausted_without_retry_info_in_status_details
        metadata = { "grpc-status-details-bin" => encode_status(Google::Rpc::QuotaFailure.new) }

        assert_raise(Fluent::UnrecoverableError) do
          write_logs_with_error(GRPC::ResourceExhausted.new("error", metadata))
        end
      end

      def test_retry_info_is_ignored_for_other_codes
        metadata = { "grpc-status-details-bin" => retry_info_status }

        assert_raise(Fluent::UnrecoverableError) do
          write_logs_with_error(GRPC::InvalidArgument.new("error", metadata))
        end
      end

      data("UNKNOWN" => GRPC::Unknown, "RESOURCE_EXHAUSTED" => GRPC::ResourceExhausted)
      def test_retryable_status_codes(error_class)
        assert_raise(error_class) do
          write_logs_with_error(error_class.new("error"), config_with_retryable_status_codes("UNKNOWN,RESOURCE_EXHAUSTED"))
        end
      end

      def test_retryable_status_codes_replaces_default
        assert_raise(Fluent::UnrecoverableError) do
          write_logs_with_error(GRPC::Unavailable.new("error"), config_with_retryable_status_codes("UNKNOWN"))
        end
      end

      def test_unknown_name_in_retryable_status_codes
        assert_raise(Fluent::ConfigError.new("unknown gRPC status code 'INVALID' in retryable_status_codes")) do
          create_driver(config_with_retryable_status_codes("UNAVAILABLE,INVALID"))
        end
      end
    end

    sub_test_case "TLS" do
      def server_credentials
        GRPC::Core::ServerCredentials.new(
          File.read(cert_file_path("ca.crt")),
          [{ private_key: File.read(cert_file_path("server.key")), cert_chain: File.read(cert_file_path("server.crt")) }],
          true
        )
      end

      def config
        <<~CONFIG
          <grpc>
            endpoint "127.0.0.1:#{@port}"
          </grpc>
          <transport tls>
            ca_path #{cert_file_path('ca.crt')}
            cert_path #{cert_file_path('client.crt')}
            private_key_path #{cert_file_path('client.key')}
          </transport>
        CONFIG
      end

      def test_send_logs_over_mutual_tls
        event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

        d = create_driver
        d.run(default_tag: "opentelemetry.test") do
          d.feed(event)
        end

        assert_equal(TestData::JSON::LOGS, @log_service.received.to_json)
      end
    end

    sub_test_case "TLS without client certificate" do
      def server_credentials
        GRPC::Core::ServerCredentials.new(
          nil,
          [{ private_key: File.read(cert_file_path("server.key")), cert_chain: File.read(cert_file_path("server.crt")) }],
          false
        )
      end

      def config
        <<~CONFIG
          <grpc>
            endpoint "127.0.0.1:#{@port}"
          </grpc>
          <transport tls>
            ca_path #{cert_file_path('ca.crt')}
            insecure true
          </transport>
        CONFIG
      end

      def test_send_logs_verifying_server_only
        event = { "type" => Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS, "message" => TestData::JSON::LOGS }

        d = create_driver
        d.run(default_tag: "opentelemetry.test") do
          d.feed(event)
        end

        assert_equal(TestData::JSON::LOGS, @log_service.received.to_json)
      end
    end

    sub_test_case "gRPC keepalive settings" do
      def test_default_keepalive_settings
        stub(::Opentelemetry::Proto::Collector::Logs::V1::LogsService::Stub).new.with_any_args do |_endpoint, _creds, **options|
          channel_args = options[:channel_args]

          assert_equal(30_000, channel_args["grpc.keepalive_time_ms"])
          assert_equal(10_000, channel_args["grpc.keepalive_timeout_ms"])
          assert_equal(1, channel_args["grpc.keepalive_permit_without_calls"])
        end

        create_driver
      end

      def test_custom_keepalive_settings
        stub(::Opentelemetry::Proto::Collector::Logs::V1::LogsService::Stub).new.with_any_args do |_endpoint, _creds, **options|
          channel_args = options[:channel_args]

          assert_equal 60_000, channel_args["grpc.keepalive_time_ms"]
          assert_equal 5_000, channel_args["grpc.keepalive_timeout_ms"]
        end

        create_driver <<~CONFIG
          <grpc>
            endpoint "127.0.0.1:#{@port}"
            keepalive_time 60
            keepalive_timeout 5
          </grpc>
        CONFIG
      end
    end
  end
end
