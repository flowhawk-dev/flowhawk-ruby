# frozen_string_literal: true

require 'opentelemetry/sdk'

# Business-flow tagging: which flow and step every span belongs to. A span inherits business.flow/business.step
# from its parent span (same process) or from baggage (another process). A span that inherits nothing and matches a
# step itself is an entry (business.entry="true"), and so is a server request or queue consumer that inherits a flow
# and matches a later step of it (handoff_step: the flow moved on to another service). Entries get the step metrics;
# an entry that continued a flow also records the time since the flow started (business.flow.elapsed), the flow's
# end-to-end time so far. Same rules as the Node and Python SDKs.
module Flowhawk
  FLOW = 'business.flow'
  STEP = 'business.step'
  ENTRY = 'business.entry'
  CUSTOMER = 'user.id'
  # Baggage key for the time a flow started (epoch milliseconds), set at its first entry and carried with the flow.
  FLOW_START = 'business.flow.start'

  # A span's flow and step, when the flow started (epoch ms, nil if unknown) and whether this span continued it into a
  # new step. Compares equal to the FlowStep with the same flow and step.
  SpanFlow = Struct.new(:flow, :step, :start, :handoff) do
    def ==(other)
      other.respond_to?(:flow) && other.respond_to?(:step) && flow == other.flow && step == other.step
    end
  end

  module Flows
    ENDED_MAX = 10_000
    # span id -> flow/step for spans still open in this process, and for recently ended ones: code keeps running
    # in a span's context after the span ends, and logs and metrics written there still belong to the flow.
    @open = {}
    @ended = {} # insertion-ordered, oldest first
    @failed = {} # span ids failed by their step's failWhen rules, insertion-ordered
    # trace id -> the span that stands for the request in this process: its entry span when it has one, else the first
    # span this process started for the trace (a server request, a consumer, a job). set_customer and record_error
    # write there, because that is the span the customer page and the flow's failure count read. Same in every SDK.
    @requests = {}
    @lock = Mutex.new

    class << self
      def remember_request(span, parent, entry)
        return unless entry || !parent.valid? || parent.remote?

        @lock.synchronize { @requests[span.context.trace_id] = span }
      end

      def forget_request(span)
        @lock.synchronize do
          held = @requests[span.context.trace_id]
          @requests.delete(span.context.trace_id) if held && held.context.span_id == span.context.span_id
        end
      end

      def held_requests
        @lock.synchronize { @requests.size }
      end

      # The span that stands for the request running now, or the active span when this process started none; nil
      # outside a recording span.
      def request_span(ctx = OpenTelemetry::Context.current)
        active = OpenTelemetry::Trace.current_span(ctx)
        return nil unless active.context.valid?

        held = @lock.synchronize { @requests[active.context.trace_id] }
        return held if held&.recording?

        active.recording? ? active : nil
      end

      def of_span_id(span_id)
        return nil if span_id.nil? || span_id == OpenTelemetry::Trace::INVALID_SPAN_ID

        @lock.synchronize { @open[span_id] || @ended[span_id] }
      end

      # Flow/step of the active span in a context (used by the logger, the metric helpers and the propagator).
      def of_context(ctx = OpenTelemetry::Context.current)
        sc = OpenTelemetry::Trace.current_span(ctx).context
        sc.valid? ? of_span_id(sc.span_id) : nil
      end

      def from_baggage(ctx)
        flow = OpenTelemetry::Baggage.value(FLOW, context: ctx)
        step = OpenTelemetry::Baggage.value(STEP, context: ctx)
        return nil unless flow && !flow.empty? && step && !step.empty?

        start = Match.parse_flow_start(OpenTelemetry::Baggage.value(FLOW_START, context: ctx), (Time.now.to_f * 1000).to_i)
        SpanFlow.new(flow, step, start, false)
      end

      def opened(span_id, fs)
        @lock.synchronize { @open[span_id] = fs }
      end

      # Moves a span's flow to the recently ended ones and returns it.
      def ended(span_id)
        @lock.synchronize do
          fs = @open.delete(span_id)
          if fs
            @ended[span_id] = fs
            @ended.shift if @ended.size > ENDED_MAX
          end
          fs
        end
      end

      def clear
        @lock.synchronize do
          @open.clear
          @requests.clear
          @ended.clear
          @failed.clear
        end
      end

      # Entry spans that ended without an error status but that their step's failWhen rules count as failed (a 402, an
      # outcome the app set). The tail decision keeps them as errors and they are exported with an error status.
      def failed_by_rule(span_id)
        @lock.synchronize do
          @failed[span_id] = true
          @failed.shift if @failed.size > ENDED_MAX
        end
      end

      def failed_by_rule?(span_id)
        @lock.synchronize { @failed.key?(span_id) }
      end
    end
  end

  # ------------------------------------------------------------ code location of database calls

  module CodeLocation
    SDK_DIR = "#{File.expand_path(__dir__)}/"
    LIB_DIRS = [RbConfig::CONFIG['rubylibdir'], RbConfig::CONFIG['rubyarchdir']].compact.map { |d| "#{d}/" }.freeze
    @skip = []

    class << self
      # Path fragments of the app's own query helpers, skipped when picking a query's code location
      # (FLOWHAWK_CODE_SKIP).
      def skip=(paths)
        @skip = Array(paths).map(&:strip).reject(&:empty?)
      end

      # Up to max stack frames in the app's own code (not Ruby itself, gems or this SDK), innermost first,
      # relative to the working directory.
      def app_frames(max = 3)
        root = "#{Dir.pwd.chomp('/')}/"
        out = []
        caller_locations(1).each do |loc|
          file = loc.absolute_path || loc.path
          next if file.nil? || file.start_with?('<') || file.include?('/gems/') || file.start_with?(SDK_DIR) ||
                  LIB_DIRS.any? { |d| file.start_with?(d) }

          out << [file.start_with?(root) ? file[root.length..] : file, loc.lineno]
          break if out.length >= max
        end
        out
      end

      # The innermost frame outside the skipped helpers, or the innermost frame when all are skipped.
      def pick(frames)
        frames.find { |f| @skip.none? { |p| f[0].include?(p) } } || frames.first
      end
    end
  end

  # ------------------------------------------------------------ span processor

  StepInstruments = Struct.new(:duration, :requests, :elapsed)

  # Tags spans with their business flow and step and records the step metrics of entry spans. Register it before
  # the TailSampler so the tail decision sees business.flow.
  class FlowTagger
    # Every span records, whatever the caller decided: with OpenTelemetry's default (parent-based) sampler a request
    # whose caller sent `traceparent ...-00` records nothing, so a caller sampling 10% would hide 90% of this service's
    # requests from the flow numbers. The tail sampler decides what is kept; step metrics count every request. Same in
    # every SDK.
    SAMPLER = OpenTelemetry::SDK::Trace::Samplers::ALWAYS_ON

    def initialize(service, instruments)
      @service = service
      @instruments = instruments
    end

    def self.str(v)
      v.is_a?(String) && !v.empty? ? v : nil
    end

    # Facts for match_step from a span's start-time attributes.
    def self.facts(name, attrs, service)
      path = str(attrs['url.path']) || str(attrs['http.target'])
      SpanFacts.new(service: service, method: str(attrs['http.request.method']) || str(attrs['http.method']),
                    path: path&.split('?', 2)&.first, span_name: name,
                    queue: str(attrs['messaging.destination.name']) || str(attrs['messaging.destination']),
                    attributes: string_attributes(attrs))
    end

    # Start-time attributes as strings for where matches: strings, numbers and booleans; arrays left out.
    def self.string_attributes(attrs)
      (attrs || {}).each_with_object({}) do |(k, v), out|
        case v
        when String then out[k.to_s] = v
        when true, false, Integer then out[k.to_s] = v.to_s
        when Float then out[k.to_s] = v.finite? && v == v.round && v.abs < 1e15 ? v.to_i.to_s : v.to_s
        end
      end
    end

    # Spans that may enter a step when they inherit no flow: a server request, a queue consumer, or a root internal
    # span (a job, a CLI command, a pipeline run). Every SDK and the collector use the same rule.
    def self.entry_kind?(kind, has_parent)
      Match.entry_match(kind, has_parent) == 'all'
    end

    def on_start(span, parent_context)
      attrs = span.attributes || {}
      if span.kind == :client && (attrs['db.system'] || attrs['db.system.name']) && !attrs['code.file.path']
        frames = CodeLocation.app_frames
        at = CodeLocation.pick(frames)
        if at
          span.set_attribute('code.file.path', at[0])
          span.set_attribute('code.line.number', at[1])
          span.set_attribute('code.stacktrace', frames.map { |f, n| "#{f}:#{n}" }.join("\n"))
        end
      end
      span_id = span.context.span_id
      start_ms = span.start_timestamp / 1e6
      parent = OpenTelemetry::Trace.current_span(parent_context).context
      inherited = (parent.valid? && !parent.remote? ? Flows.of_span_id(parent.span_id) : nil) || Flows.from_baggage(parent_context)
      if self.class.str(attrs[FLOW]) && self.class.str(attrs[STEP])
        # Set explicitly (with_step): already an entry. It continues the flow it runs in when that is the same flow.
        cont = inherited && inherited.flow == attrs[FLOW] && inherited.step != attrs[STEP] && inherited.start
        Flows.opened(span_id, SpanFlow.new(attrs[FLOW], attrs[STEP], cont ? inherited.start : start_ms, cont ? true : false))
        Flows.remember_request(span, parent, true)
        return
      end
      fs = nil
      entry = false
      # Matching needs the business map; until a config arrives nothing is matched.
      cfg = State.config
      if inherited
        nxt = cfg && Match.handoff_step(cfg['map'], inherited, span.kind, self.class.facts(span.name, attrs, @service))
        if nxt
          fs = SpanFlow.new(nxt.flow, nxt.step, inherited.start, !inherited.start.nil?)
          entry = true
        else
          fs = SpanFlow.new(inherited.flow, inherited.step, inherited.start, false)
        end
      elsif cfg
        may = Match.entry_match(span.kind, parent.valid?)
        m = may == 'none' ? nil : Match.match_step(cfg['map'], self.class.facts(span.name, attrs, @service), may == 'inner')
        if m
          fs = SpanFlow.new(m.flow, m.step, start_ms, false)
          entry = true
        end
      end
      Flows.remember_request(span, parent, entry)
      return unless fs

      span.set_attribute(FLOW, fs.flow)
      span.set_attribute(STEP, fs.step)
      span.set_attribute(ENTRY, 'true') if entry
      Flows.opened(span_id, fs)
    end

    def on_finish(span)
      Flows.forget_request(span)
      fs = Flows.ended(span.context.span_id)
      attrs = span.attributes || {}
      return unless attrs[ENTRY] == 'true'

      flow = attrs[FLOW].to_s
      step = attrs[STEP].to_s
      error = span.status.code == OpenTelemetry::Trace::Status::ERROR
      cfg = State.config
      failed = cfg ? Match.step_failed?(cfg['map'], FlowStep.new(flow, step), self.class.string_attributes(attrs), error) : error
      Flows.failed_by_rule(span.context.span_id) if failed && !error
      p = State.policy_for(flow)
      return if p && p['metrics']['enabled'] == false

      ins = @instruments.call
      return unless ins

      labels = { FLOW => flow, STEP => step, 'status' => failed ? 'error' : 'ok' }
      ins.duration.record((span.end_timestamp - span.start_timestamp) / 1e6, attributes: labels)
      ins.requests.add(1, attributes: labels)
      return unless fs.respond_to?(:handoff) && fs.handoff && fs.start && ins.elapsed

      ins.elapsed.record(Match.flow_elapsed_ms(fs.start, span.end_timestamp / 1e6), attributes: labels)
    end

    def force_flush(timeout: nil)
      OpenTelemetry::SDK::Trace::Export::SUCCESS
    end

    def shutdown(timeout: nil)
      Flows.clear
      OpenTelemetry::SDK::Trace::Export::SUCCESS
    end
  end

  # ------------------------------------------------------------ propagation

  # W3C baggage propagator that also writes business.flow/business.step for the current span, so the next service
  # inherits the flow. Use it instead of (not next to) the baggage propagator.
  class BusinessBaggagePropagator
    def initialize
      @inner = OpenTelemetry::Baggage::Propagation.text_map_propagator
    end

    def inject(carrier, context: OpenTelemetry::Context.current, setter: OpenTelemetry::Context::Propagation.text_map_setter)
      fs = Flows.of_context(context)
      if fs
        context = OpenTelemetry::Baggage.set_value(FLOW, fs.flow, context: context)
        context = OpenTelemetry::Baggage.set_value(STEP, fs.step, context: context)
        start = fs.respond_to?(:start) ? fs.start : nil
        context = if start
                    OpenTelemetry::Baggage.set_value(FLOW_START, start.round.to_s, context: context)
                  else
                    OpenTelemetry::Baggage.remove_value(FLOW_START, context: context)
                  end
      end
      @inner.inject(carrier, context: context, setter: setter)
    end

    def extract(carrier, context: OpenTelemetry::Context.current, getter: OpenTelemetry::Context::Propagation.text_map_getter)
      @inner.extract(carrier, context: context, getter: getter)
    end

    def fields
      @inner.fields
    end
  end
end
