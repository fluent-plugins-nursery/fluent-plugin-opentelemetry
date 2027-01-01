# frozen_string_literal: true

require "fluent/plugin/buffer"
require "fluent/plugin/opentelemetry/grpc_tls"
require "fluent/plugin/opentelemetry/response"
require "opentelemetry/proto/collector/logs/v1/logs_service_services_pb"
require "opentelemetry/proto/collector/metrics/v1/metrics_service_services_pb"
require "opentelemetry/proto/collector/trace/v1/trace_service_services_pb"

module Fluent::Plugin::Opentelemetry
  class GrpcInputHandler
    class ServiceHandler
      class Logs < Opentelemetry::Proto::Collector::Logs::V1::LogsService::Service
        def callback=(block)
          @callback = block
        end

        def export(req, _call)
          @callback.call(req)
        end
      end

      class Metrics < Opentelemetry::Proto::Collector::Metrics::V1::MetricsService::Service
        def callback=(block)
          @callback = block
        end

        def export(req, _call)
          @callback.call(req)
        end
      end

      class Traces < Opentelemetry::Proto::Collector::Trace::V1::TraceService::Service
        def callback=(block)
          @callback = block
        end

        def export(req, _call)
          @callback.call(req)
        end
      end
    end

    class ExceptionInterceptor < GRPC::ServerInterceptor
      def initialize(logger)
        super()
        @logger = logger
      end

      def request_response(request:, call:, method:)
        # gRPC passes nil when it could not receive a message, such as one larger than message_size_limit.
        raise GRPC::InvalidArgument, "no message, or larger than message_size_limit" unless request

        # call actual service
        yield
      rescue Fluent::Plugin::Buffer::BufferOverflowError => e
        log_error(method, e)
        # The client retries UNAVAILABLE, but it drops the data with UNKNOWN that gRPC returns by default.
        raise GRPC::Unavailable, e.message
      rescue StandardError => e
        log_error(method, e)
        raise
      end

      private

      def log_error(method, error)
        @logger.error("failed to process gRPC request", method: "#{method.owner}##{method.name}", error: error)
      end
    end

    def initialize(grpc_config, transport_config, logger)
      @grpc_config = grpc_config
      @logger = logger
      @credentials = Fluent::Plugin::Opentelemetry::GrpcTLS.server_credentials(transport_config)
    end

    def run(logs:, metrics:, traces:)
      server_args = {
        "grpc.max_receive_message_length" => @grpc_config.message_size_limit,
        # Release the threads of clients that went down. gRPC checks it only every 2 hours by default.
        "grpc.keepalive_time_ms" => 60_000
      }
      @server = GRPC::RpcServer.new(pool_size: @grpc_config.thread_pool_size, server_args: server_args, interceptors: [ExceptionInterceptor.new(@logger)])
      @server.add_http2_port("#{@grpc_config.bind}:#{@grpc_config.port}", @credentials)

      logs_handler = ServiceHandler::Logs.new
      logs_handler.callback = lambda { |request|
        logs.call(request.to_json)
        Fluent::Plugin::Opentelemetry::Response::Logs.build
      }
      @server.handle(logs_handler)

      metrics_handler = ServiceHandler::Metrics.new
      metrics_handler.callback = lambda { |request|
        metrics.call(request.to_json)
        Fluent::Plugin::Opentelemetry::Response::Metrics.build
      }
      @server.handle(metrics_handler)

      traces_handler = ServiceHandler::Traces.new
      traces_handler.callback = lambda { |request|
        traces.call(request.to_json)
        Fluent::Plugin::Opentelemetry::Response::Traces.build
      }
      @server.handle(traces_handler)

      @server.run_till_terminated
    end

    def stop
      @server.stop
    end
  end
end
