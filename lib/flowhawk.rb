# frozen_string_literal: true

# Flowhawk for Ruby: the OpenTelemetry Ruby SDK plus business-flow tagging and remote-controlled collection; the
# Ruby twin of @flowhawk/sdk-node and flowhawk-sdk (Python). Usage, before the app loads (config/initializers or
# the top of config.ru):
#
#   require 'flowhawk'
#   Flowhawk.init(service: 'orders')
#   use(*Flowhawk.middleware) # plain Rack and Sinatra apps; Rails gets it from opentelemetry-instrumentation-rails
require 'socket'
require 'opentelemetry/sdk'
require 'opentelemetry-metrics-sdk'
require 'opentelemetry-logs-sdk'

module Flowhawk
  VERSION = '0.1.0'
  SDK_SCOPE = 'flowhawk-sdk'
end

require_relative 'flowhawk/config'
require_relative 'flowhawk/match'
require_relative 'flowhawk/state'
require_relative 'flowhawk/tagging'
require_relative 'flowhawk/sentry'
require_relative 'flowhawk/tail'
require_relative 'flowhawk/control'
require_relative 'flowhawk/app_metrics'
require_relative 'flowhawk/runtime'
require_relative 'flowhawk/llm'
require_relative 'flowhawk/logs'
require_relative 'flowhawk/sqlcomment'

module Flowhawk
  # Fine buckets so the platform's p95 from business.step.duration is close to the true one (same as the other SDKs).
  STEP_BUCKETS = [2, 5, 10, 15, 25, 40, 60, 80, 100, 150, 200, 300, 400, 500, 750, 1000, 1500, 2000, 3000, 4000, 5000, 7500, 10_000, 20_000, 30_000, 60_000, 120_000, 300_000, 600_000, 1_800_000, 3_600_000, 7_200_000, 14_400_000, 43_200_000, 86_400_000].freeze

  # Delta temporality: each export carries only its interval, so the platform's rollups can sum rows (what
  # OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=delta selects). Up-down counters stay cumulative.
  class DeltaSum < OpenTelemetry::SDK::Metrics::Aggregation::Sum
    def initialize(aggregation_temporality: :delta, **)
      super
    end
  end

  class DeltaHistogram < OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram
    def initialize(aggregation_temporality: :delta, **)
      super
    end
  end

  DELTA_AGGREGATION = { counter: DeltaSum, histogram: DeltaHistogram }.freeze

  @lock = Mutex.new
  @parts = nil
  @instruments = nil

  class << self
    # Starts tracing, metrics, logs and remote control, and sets the global OpenTelemetry providers and propagator.
    # Call it once, before the app loads; later calls do nothing. Every option has an environment default:
    # service OTEL_SERVICE_NAME, version FLOWHAWK_SERVICE_VERSION, environment FLOWHAWK_ENVIRONMENT (then RAILS_ENV
    # and RACK_ENV), endpoint OTEL_EXPORTER_OTLP_ENDPOINT, control_url FLOWHAWK_CONTROL_URL, api_key
    # FLOWHAWK_API_KEY (the workspace ingest key, sent as the bearer token on OTLP exports and /v1/opamp) and
    # code_skip FLOWHAWK_CODE_SKIP (path fragments of your own query helpers, skipped when recording where a
    # query is called). sql_comments: SQL comment tags (flow, step, service, and traceparent on sampled traces) on
    # queries sent through pg and mysql2 and from tag_sql; default on, FLOWHAWK_SQL_COMMENTS=off turns them off.
    # instrument: false skips installing the OpenTelemetry instrumentations.
    def init(service: nil, version: nil, environment: nil, endpoint: nil, control_url: nil, api_key: nil, code_skip: nil,
             sql_comments: nil, instrument: true)
      @lock.synchronize do
        return if @parts

        @parts = {}
      end
      service ||= env('OTEL_SERVICE_NAME') || 'unknown_service:ruby'
      version ||= env('FLOWHAWK_SERVICE_VERSION') || '0.0.0'
      environment ||= env('FLOWHAWK_ENVIRONMENT') || env('RAILS_ENV') || env('RACK_ENV') || 'development'
      endpoint = (endpoint || env('OTEL_EXPORTER_OTLP_ENDPOINT') || 'http://localhost:4318').chomp('/')
      api_key ||= env('FLOWHAWK_API_KEY')
      headers = ControlClient.auth_headers(api_key)
      plain = ControlClient.plain_http_key_warning(endpoint, api_key)
      Kernel.warn("[flowhawk-sdk] #{plain}") if plain
      CodeLocation.skip = code_skip || env('FLOWHAWK_CODE_SKIP').to_s.split(',')

      # host.name as the other SDKs set it; OTEL_RESOURCE_ATTRIBUTES still wins.
      resource = OpenTelemetry::SDK::Resources::Resource.create('host.name' => Socket.gethostname)
                                                         .merge(OpenTelemetry::SDK::Resources::Resource.default)
                                                         .merge(OpenTelemetry::SDK::Resources::Resource.create('service.name' => service, 'service.version' => version, 'deployment.environment' => environment))
                                                         .merge(OpenTelemetry::SDK::Resources::Resource.telemetry_sdk)

      require 'opentelemetry-exporter-otlp'
      require 'opentelemetry-exporter-otlp-metrics'
      require 'opentelemetry-exporter-otlp-logs'
      # Record every request, even when the caller didn't sample it; the tail sampler decides what is kept.
      tp = OpenTelemetry::SDK::Trace::TracerProvider.new(resource: resource, sampler: FlowTagger::SAMPLER)
      # Tagging runs first so the tail decision sees business.flow.
      tp.add_span_processor(FlowTagger.new(service, -> { @instruments }))
      tp.add_span_processor(TailSampler.new(OpenTelemetry::SDK::Trace::Export::BatchSpanProcessor.new(
        OpenTelemetry::Exporter::OTLP::Exporter.new(endpoint: "#{endpoint}/v1/traces", headers: headers)
      )))
      OpenTelemetry.tracer_provider = tp

      mp = OpenTelemetry::SDK::Metrics::MeterProvider.new(resource: resource)
      add_step_view(mp)
      reader = OpenTelemetry::SDK::Metrics::Export::PeriodicMetricReader.new(
        exporter: OpenTelemetry::Exporter::OTLP::Metrics::MetricsExporter.new(endpoint: "#{endpoint}/v1/metrics", headers: headers, default_aggregation: DELTA_AGGREGATION),
        export_interval_millis: 15_000
      )
      reader.singleton_class.prepend(AppMetrics::ReadGauges)
      mp.add_metric_reader(reader)
      OpenTelemetry.meter_provider = mp

      lp = OpenTelemetry::SDK::Logs::LoggerProvider.new(resource: resource)
      lp.add_log_record_processor(PolicyLogProcessor.new(OpenTelemetry::SDK::Logs::Export::BatchLogRecordProcessor.new(
        OpenTelemetry::Exporter::OTLP::Logs::LogsExporter.new(endpoint: "#{endpoint}/v1/logs", headers: headers)
      )))
      OpenTelemetry.logger_provider = lp

      OpenTelemetry.propagation = OpenTelemetry::Context::Propagation::CompositeTextMapPropagator.compose_propagators(
        # Sentry first, so a traceparent sent too wins (mobile apps send sentry-trace).
        [SentryTracePropagator.new, OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator, BusinessBaggagePropagator.new]
      )

      @instruments = make_instruments(mp.meter(SDK_SCOPE))
      AppMetrics.reset
      RuntimeMetrics.start(service)
      install_instrumentation if instrument
      sql_comments = env('FLOWHAWK_SQL_COMMENTS') != 'off' if sql_comments.nil?
      SqlComment.set(sql_comments, service)
      SqlComment.instrument if sql_comments

      control = ControlClient.new(control_url || env('FLOWHAWK_CONTROL_URL') || 'http://localhost:4000', service, version, api_key)
      control.start
      @lock.synchronize { @parts = { tp: tp, mp: mp, lp: lp, control: control } }
      # $! is the exception ending the process, if one is: send it before the final flush.
      at_exit do
        report_uncaught($!) if $!
        shutdown
      end
      nil
    end

    # An exception nothing rescued, sent as a FATAL log with exception.type, exception.message,
    # exception.stacktrace and error.mechanism, so it shows in Issues. A normal exit (SystemExit, Interrupt) is
    # not an error. Same as the other SDKs.
    def report_uncaught(error)
      return if error.is_a?(SystemExit) || error.is_a?(Interrupt) || error.is_a?(SignalException)

      OpenTelemetry.logger_provider.logger(name: SDK_SCOPE).on_emit(
        severity_text: 'FATAL', severity_number: 21, body: "Uncaught #{error.class}: #{error.message}",
        attributes: Logger.exception_attributes(error).merge('error.mechanism' => 'uncaught exception')
      )
    rescue StandardError
      nil
    end

    # Flushes and stops telemetry. Safe to call more than once.
    def shutdown
      parts = @lock.synchronize do
        p = @parts
        @parts = nil
        @instruments = nil
        p
      end
      return unless parts && parts[:tp]

      parts[:control].stop
      %i[tp mp lp].each do |k|
        parts[k].shutdown
      rescue StandardError
        nil
      end
      nil
    end

    # The remote config currently applied as { 'hash' => ..., 'config' => ... }, or nil before the first one arrives.
    def current_config
      a = State.applied
      a ? { 'hash' => a.config_hash, 'config' => a.config } : nil
    end

    # The business flow and step of the active span, or nil.
    def current_flow
      fs = Flows.of_context
      fs && FlowStep.new(fs.flow, fs.step)
    end

    # Names the customer the running request is for (a user, an account, a tenant: whatever your app calls one), as
    # user.id on the request's span. Their page then lists this request, and an issue counts them among the people it
    # hit. Send an id, not an email address or a name. False when no request is running or the id is empty.
    def set_customer(id)
      cid = id.to_s.strip
      span = Flows.request_span
      return false if span.nil? || cid.empty?

      span.set_attribute(CUSTOMER, cid)
      active = OpenTelemetry::Trace.current_span
      active.set_attribute(CUSTOMER, cid) if active.recording? && active.context.span_id != span.context.span_id
      true
    end

    # Records an exception your code rescued and handled (so nothing re-raised it) on the running request: it becomes
    # an issue with its stack trace, and the request counts as failed. False when no request is running.
    def record_error(error)
      span = Flows.request_span
      return false if span.nil? || !error.is_a?(Exception)

      span.record_exception(error)
      span.status = OpenTelemetry::Trace::Status.error(error.message)
      true
    end

    # Runs a background job (queue consumer, cron) as a business step entry: a new root span with business.* set.
    # An exception marks the span as an error and propagates.
    def with_step(flow, step, span_name: nil, &block)
      span = OpenTelemetry.tracer_provider.tracer(SDK_SCOPE).start_span(
        span_name || step, with_parent: OpenTelemetry::Context.empty, attributes: { FLOW => flow, STEP => step, ENTRY => 'true' }
      )
      begin
        OpenTelemetry::Trace.with_span(span, &block)
      rescue Exception => e # rubocop:disable Lint/RescueException
        span.record_exception(e)
        span.status = OpenTelemetry::Trace::Status.error(e.message)
        raise
      ensure
        span.finish
      end
    end

    # Adds to a counter (orders placed, emails sent). Inside a request it carries the request's flow and step.
    def count(name, value = 1, labels: nil, unit: nil, description: nil)
      attrs = AppMetrics.point_labels(name, labels, Flows.of_context)
      AppMetrics.instrument(:counter, name, unit, description).add(value, attributes: attrs) if attrs
    end

    # Records a distribution (render time, basket size).
    def histogram(name, value, labels: nil, unit: nil, description: nil)
      attrs = AppMetrics.point_labels(name, labels, Flows.of_context)
      AppMetrics.instrument(:histogram, name, unit, description).record(value, attributes: attrs) if attrs
    end

    # Moves a value up or down (items in a queue, open connections).
    def up_down(name, delta, labels: nil, unit: nil, description: nil)
      attrs = AppMetrics.point_labels(name, labels, Flows.of_context)
      AppMetrics.instrument(:up_down, name, unit, description).add(delta, attributes: attrs) if attrs
    end

    # Reports a value read on each export (queue depth, pool usage): the block returns a number, or [value, labels]
    # pairs. Read outside any request, so it reaches flows through the service unless the labels name a flow.
    def gauge(name, labels: nil, unit: nil, description: nil, &read)
      AppMetrics.gauge(name, labels, unit, description, read)
    end

    # A gen_ai span for one model call: with a block, the span is current while it runs and ends after it;
    # without one, call #record and #span.finish yourself.
    def trace_llm(system:, model:, operation: 'chat', input: nil, max_tokens: nil, temperature: nil, &block)
      call = LlmCall.new(system: system, model: model, operation: operation, input: input, max_tokens: max_tokens, temperature: temperature)
      block ? call.run(&block) : call
    end

    # Appends SQL comment tags to a query for a driver other than pg and mysql2 (which are tagged automatically):
    # conn.execute(Flowhawk.tag_sql('SELECT ...')). Leaves a query that already has tags alone.
    def tag_sql(sql)
      SqlComment.tag(sql)
    end

    # The SQL comment for the current request, or "" outside a flow and trace.
    def sql_comment
      SqlComment.comment
    end

    # Flowhawk.logger.info('message', 'attr' => 1): log records with the request's trace, flow and step.
    def logger
      @logger ||= Logger.new
    end

    # Rack middleware that traces incoming requests so they can be matched to business steps:
    # `use(*Flowhawk.middleware)` in config.ru or Sinatra.
    def middleware
      OpenTelemetry::Instrumentation::Rack::Instrumentation.instance.middleware_args
    end

    # @api private
    def make_instruments(meter)
      StepInstruments.new(
        meter.create_histogram('business.step.duration', unit: 'ms', description: 'Duration of business step entries'),
        meter.create_counter('business.step.requests', description: 'Business step entries'),
        # A step entry that continued a flow from another service or a queue: the time since the flow's first step started.
        meter.create_histogram('business.flow.elapsed', unit: 'ms', description: "Time from a flow's start to the end of a later step")
      )
    end

    # @api private
    def add_step_view(meter_provider)
      %w[business.step.duration business.flow.elapsed].each do |name|
        meter_provider.add_view(name, type: :histogram,
                                      aggregation: OpenTelemetry::SDK::Metrics::Aggregation::ExplicitBucketHistogram.new(aggregation_temporality: :delta, boundaries: STEP_BUCKETS))
      end
    end

    private

    def env(key)
      v = ENV.fetch(key, nil)
      v.nil? || v.empty? ? nil : v
    end

    # Rack, Net::HTTP and Logger come with this gem; any other instrumentation gem the app has
    # (opentelemetry-instrumentation-all, -rails, -pg, ...) is installed too. A missing or failing one is skipped.
    def install_instrumentation
      %w[all rack net_http logger].each do |name|
        require "opentelemetry-instrumentation-#{name}"
      rescue LoadError
        nil # opentelemetry-instrumentation-all is optional
      end
      OpenTelemetry::Instrumentation.registry.install_all
      # The SDK's own logger (exporter errors) would feed back into the exported logs.
      OpenTelemetry.logger.skip_otel_emit = true if OpenTelemetry.logger.respond_to?(:skip_otel_emit=)
    rescue StandardError => e
      Kernel.warn("[flowhawk-sdk] instrumentation: #{e.message}")
    end
  end
end
