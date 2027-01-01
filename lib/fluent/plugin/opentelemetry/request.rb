# frozen_string_literal: true

require "fluent/plugin/opentelemetry/constant"
require "opentelemetry/proto/collector/logs/v1/logs_service_pb"
require "opentelemetry/proto/collector/metrics/v1/metrics_service_pb"
require "opentelemetry/proto/collector/trace/v1/trace_service_pb"

require "google/protobuf"

class Fluent::Plugin::Opentelemetry::Request
  MESSAGE_CLASSES = {
    Fluent::Plugin::Opentelemetry::RECORD_TYPE_LOGS => Opentelemetry::Proto::Collector::Logs::V1::ExportLogsServiceRequest,
    Fluent::Plugin::Opentelemetry::RECORD_TYPE_METRICS => Opentelemetry::Proto::Collector::Metrics::V1::ExportMetricsServiceRequest,
    Fluent::Plugin::Opentelemetry::RECORD_TYPE_TRACES => Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest
  }.freeze
  private_constant :MESSAGE_CLASSES

  def self.decode_record(record, logger)
    message_class = MESSAGE_CLASSES.fetch(record["type"])
    message_class.decode_json(record["message"])
  rescue Google::Protobuf::ParseError => e
    message = message_class.decode_json(record["message"], ignore_unknown_fields: true)
    # The message is ASCII-8BIT, and the JSON formatter of Fluentd fails when it contains a non-ASCII field name.
    # Remove the position, because it differs for each request and ignore_same_log_interval does not work with it.
    reason = e.message.dup.force_encoding(Encoding::UTF_8).scrub.sub(/\A.*?@\d+:\d+: /, "")
    logger.warn("ignored unknown fields or enum names, and the receiver does not get them", type: record["type"], error: reason)
    message
  end

  class Logs
    def initialize(body, ignore_unknown_fields: true)
      @request =
        if body.start_with?("{")
          Opentelemetry::Proto::Collector::Logs::V1::ExportLogsServiceRequest.decode_json(body, ignore_unknown_fields: ignore_unknown_fields)
        else
          Opentelemetry::Proto::Collector::Logs::V1::ExportLogsServiceRequest.decode(body)
        end
    end

    def body
      @request.to_proto
    end

    def record
      @request.to_json
    end
  end

  class Metrics
    def initialize(body, ignore_unknown_fields: true)
      @request =
        if body.start_with?("{")
          Opentelemetry::Proto::Collector::Metrics::V1::ExportMetricsServiceRequest.decode_json(body, ignore_unknown_fields: ignore_unknown_fields)
        else
          Opentelemetry::Proto::Collector::Metrics::V1::ExportMetricsServiceRequest.decode(body)
        end
    end

    def body
      @request.to_proto
    end

    def record
      @request.to_json
    end
  end

  class Traces
    def initialize(body, ignore_unknown_fields: true)
      @request =
        if body.start_with?("{")
          Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest.decode_json(body, ignore_unknown_fields: ignore_unknown_fields)
        else
          Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest.decode(body)
        end
    end

    def body
      @request.to_proto
    end

    def record
      @request.to_json
    end
  end
end
