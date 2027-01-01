# frozen_string_literal: true

require "fluent/plugin/input"
require "fluent/plugin/opentelemetry/constant"
require "fluent/plugin/opentelemetry/grpc_tls"
require "fluent/plugin/opentelemetry/http_input_handler"
require "fluent/plugin_helper/http_server"
require "fluent/plugin_helper/thread"

begin
  require "grpc"

  require "fluent/plugin/opentelemetry/grpc_input_handler"
rescue LoadError
end

module Fluent::Plugin
  class OpentelemetryInput < Input
    Fluent::Plugin.register_input("opentelemetry", self)

    helpers :thread, :http_server

    # gRPC takes the limit as a 32-bit signed integer, and a negative value disables it.
    GRPC_MESSAGE_SIZE_LIMIT_RANGE = (0..((2**31) - 1))
    private_constant :GRPC_MESSAGE_SIZE_LIMIT_RANGE

    desc "The tag of the event."
    config_param :tag, :string

    config_section :http, required: false, multi: false, init: false, param_name: :http_config do
      desc "The address to bind to."
      config_param :bind, :string, default: "0.0.0.0"
      desc "The port to listen to."
      config_param :port, :integer, default: 4318

      desc "The size limit of the POSTed element. This value should be larger than the 'chunk_limit_size' in out_opentelemetry plugin."
      config_param :body_size_limit, :size, default: 32 * 1024 * 1024
      desc "The size limit of the decompressed element."
      config_param :decompression_size_limit, :size, default: 256 * 1024 * 1024
    end

    config_section :grpc, required: false, multi: false, init: false, param_name: :grpc_config do
      desc "The address to bind to."
      config_param :bind, :string, default: "0.0.0.0"
      desc "The port to listen to."
      config_param :port, :integer, default: 4317
      desc "The size limit of the received message. It is also applied to the decompressed message."
      config_param :message_size_limit, :size, default: 32 * 1024 * 1024
      desc "The number of threads to process requests. A request is rejected with RESOURCE_EXHAUSTED when all threads are busy."
      config_param :thread_pool_size, :integer, default: 100
    end

    config_section :transport, required: false, multi: false, init: false, param_name: :transport_config do
      config_argument :protocol, :enum, list: [:tls], default: nil
    end

    def configure(conf)
      super

      expand_tag_placeholders(@tag)

      if @grpc_config && !defined?(GRPC)
        raise Fluent::ConfigError, "To use gRPC feature, please install grpc gem such as 'fluent-gem install grpc'."
      end

      unless [@http_config, @grpc_config].any?
        raise Fluent::ConfigError, "Please configure either <http> or <grpc> section, or both."
      end

      if @grpc_config
        unless GRPC_MESSAGE_SIZE_LIMIT_RANGE.cover?(@grpc_config.message_size_limit)
          raise Fluent::ConfigError, "message_size_limit must be between 0 and #{GRPC_MESSAGE_SIZE_LIMIT_RANGE.max} bytes"
        end

        unless @grpc_config.thread_pool_size.positive?
          raise Fluent::ConfigError, "thread_pool_size must be 1 or more"
        end

        Opentelemetry::GrpcTLS.validate_server!(@transport_config)
      end
    end

    def start
      super

      if @http_config
        http_handler = Opentelemetry::HttpInputHandler.new(@http_config, log)
        http_server_create_http_server(:in_opentelemetry_http_server, addr: @http_config.bind, port: @http_config.port, logger: log) do |serv|
          serv.post("/v1/logs") do |req|
            http_handler.logs(req) { |record| router.emit(tag_for(Opentelemetry::RECORD_TYPE_LOGS), Fluent::EventTime.now, { "type" => Opentelemetry::RECORD_TYPE_LOGS, "message" => record }) }
          end
          serv.post("/v1/metrics") do |req|
            http_handler.metrics(req) { |record| router.emit(tag_for(Opentelemetry::RECORD_TYPE_METRICS), Fluent::EventTime.now, { "type" => Opentelemetry::RECORD_TYPE_METRICS, "message" => record }) }
          end
          serv.post("/v1/traces") do |req|
            http_handler.traces(req) { |record| router.emit(tag_for(Opentelemetry::RECORD_TYPE_TRACES), Fluent::EventTime.now, { "type" => Opentelemetry::RECORD_TYPE_TRACES, "message" => record }) }
          end
        end
      end

      if @grpc_config
        @grpc_handler = Opentelemetry::GrpcInputHandler.new(@grpc_config, @transport_config, log)
        thread_create(:in_opentelemetry_grpc_server) do
          @grpc_handler.run(
            logs: lambda { |record|
              router.emit(tag_for(Opentelemetry::RECORD_TYPE_LOGS), Fluent::EventTime.now, { "type" => Opentelemetry::RECORD_TYPE_LOGS, "message" => record })
            },
            metrics: lambda { |record|
              router.emit(tag_for(Opentelemetry::RECORD_TYPE_METRICS), Fluent::EventTime.now, { "type" => Opentelemetry::RECORD_TYPE_METRICS, "message" => record })
            },
            traces: lambda { |record|
              router.emit(tag_for(Opentelemetry::RECORD_TYPE_TRACES), Fluent::EventTime.now, { "type" => Opentelemetry::RECORD_TYPE_TRACES, "message" => record })
            }
          )
        end
      end
    end

    def stop
      @grpc_handler&.stop

      super
    end

    private

    def expand_tag_placeholders(tag)
      @expand_tag_placeholders ||= {
        Opentelemetry::RECORD_TYPE_LOGS => tag.gsub(Opentelemetry::PLACEHOLDER_TYPE, Opentelemetry::PLACEHOLDER_TYPE_LOGS),
        Opentelemetry::RECORD_TYPE_METRICS => tag.gsub(Opentelemetry::PLACEHOLDER_TYPE, Opentelemetry::PLACEHOLDER_TYPE_METRICS),
        Opentelemetry::RECORD_TYPE_TRACES => tag.gsub(Opentelemetry::PLACEHOLDER_TYPE, Opentelemetry::PLACEHOLDER_TYPE_TRACES)
      }
    end

    def tag_for(type)
      @expand_tag_placeholders[type]
    end
  end
end
