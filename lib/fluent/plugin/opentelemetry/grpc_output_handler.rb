# frozen_string_literal: true

require "opentelemetry/proto/collector/logs/v1/logs_service_pb"
require "opentelemetry/proto/collector/logs/v1/logs_service_services_pb"
require "opentelemetry/proto/collector/metrics/v1/metrics_service_pb"
require "opentelemetry/proto/collector/metrics/v1/metrics_service_services_pb"
require "opentelemetry/proto/collector/trace/v1/trace_service_pb"
require "opentelemetry/proto/collector/trace/v1/trace_service_services_pb"

require "fluent/plugin/opentelemetry/constant"
require "fluent/plugin/opentelemetry/grpc_tls"
require "google/protobuf"
require "google/protobuf/well_known_types"
require "google/rpc/error_details_pb"
require "google/rpc/status_pb"

class Fluent::Plugin::Opentelemetry::GrpcOutputHandler
  STATUS_CODES = GRPC::Core::StatusCodes.constants.to_h { |name| [name.to_s, GRPC::Core::StatusCodes.const_get(name)] }.freeze
  private_constant :STATUS_CODES

  class ServiceStub
    class Logs
      def initialize(host, creds, **kw)
        @stub = Opentelemetry::Proto::Collector::Logs::V1::LogsService::Stub.new(host, creds, **kw)
      end

      def export(json, **kw)
        message = Opentelemetry::Proto::Collector::Logs::V1::ExportLogsServiceRequest.decode_json(json, ignore_unknown_fields: true)
        @stub.export(message, **kw)
      end
    end

    class Metrics
      def initialize(host, creds, **kw)
        @stub = Opentelemetry::Proto::Collector::Metrics::V1::MetricsService::Stub.new(host, creds, **kw)
      end

      def export(json, **kw)
        message = Opentelemetry::Proto::Collector::Metrics::V1::ExportMetricsServiceRequest.decode_json(json, ignore_unknown_fields: true)
        @stub.export(message, **kw)
      end
    end

    class Traces
      def initialize(host, creds, **kw)
        @stub = Opentelemetry::Proto::Collector::Trace::V1::TraceService::Stub.new(host, creds, **kw)
      end

      def export(json, **kw)
        message = Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest.decode_json(json, ignore_unknown_fields: true)
        @stub.export(message, **kw)
      end
    end
  end

  def initialize(grpc_config, transport_config, logger)
    @grpc_config = grpc_config
    @transport_config = transport_config
    @logger = logger
    @retryable_status_codes = @grpc_config.retryable_status_codes.map do |name|
      STATUS_CODES.fetch(name) { raise Fluent::ConfigError, "unknown gRPC status code '#{name}' in retryable_status_codes" }
    end

    channel_args = {}
    channel_args = GRPC::Core::CompressionOptions.new({ default_algorithm: :gzip }).to_channel_arg_hash if @grpc_config.compress == :gzip
    channel_args["grpc.keepalive_time_ms"] = grpc_config.keepalive_time * 1000
    channel_args["grpc.keepalive_timeout_ms"] = grpc_config.keepalive_timeout * 1000
    channel_args["grpc.keepalive_permit_without_calls"] = 1
    # gRPC replaces the status with RESOURCE_EXHAUSTED when the error message exceeds this limit, 8KB by default.
    channel_args["grpc.max_metadata_size"] = 64 * 1024
    credentials = Fluent::Plugin::Opentelemetry::GrpcTLS.channel_credentials(@transport_config)
    @services = {
      Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS => ServiceStub::Logs.new(@grpc_config.endpoint, credentials, channel_args: channel_args),
      Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS => ServiceStub::Metrics.new(@grpc_config.endpoint, credentials, channel_args: channel_args),
      Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES => ServiceStub::Traces.new(@grpc_config.endpoint, credentials, channel_args: channel_args)
    }
  end

  def export(record)
    msg = record["message"]

    service = @services[record["type"]]
    raise ::Fluent::UnrecoverableError, "got unknown record type '#{record['type']}'" unless service

    begin
      service.export(msg, deadline: Time.now + @grpc_config.timeout)
    rescue Google::Protobuf::ParseError => e
      # The message format does not comply with the OpenTelemetry protocol.
      raise ::Fluent::UnrecoverableError, e.message
    rescue GRPC::BadStatus => e
      raise if retryable?(e)

      raise ::Fluent::UnrecoverableError, "got unrecoverable error response from '#{@grpc_config.endpoint}', #{e.class}: #{e.message}"
    end
  end

  private

  def retryable?(error)
    return true if @retryable_status_codes.include?(error.code)

    error.code == GRPC::Core::StatusCodes::RESOURCE_EXHAUSTED && retry_info?(error)
  end

  def retry_info?(error)
    # The value is an Array when the peer sends the trailer more than once.
    Array(error.metadata["grpc-status-details-bin"]).any? do |status|
      Google::Rpc::Status.decode(status).details.any? { |detail| detail.is(Google::Rpc::RetryInfo) }
    rescue Google::Protobuf::ParseError
      false
    end
  end
end
