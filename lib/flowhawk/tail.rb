# frozen_string_literal: true

require 'opentelemetry/sdk'

# Per-process tail decision. Spans are buffered per trace until the trace's local root (no parent, or a remote
# parent) ends; then the whole trace is kept or dropped by the flow's collection policy and forwarded to the
# export processor. Same rules as the Node and Python SDKs.
module Flowhawk
  Decision = Struct.new(:keep, :reason, :sample_rate) do
    def initialize(keep, reason = nil, sample_rate = 1)
      super
    end
  end

  class TailSampler
    DROP = Decision.new(false).freeze

    # An ended span with the policy's drop/redact and the decision's tags applied: what the export processor sees.
    class FinalSpan
      attr_reader :context

      def initialize(span, data)
        @context = span.context
        @data = data
      end

      def to_span_data
        @data
      end
    end

    class << self
      # parseInt(s, 16): the longest hex prefix, NaN if there is none.
      def parse_hex_prefix(s)
        m = s[/\A[0-9a-fA-F]+/]
        m ? m.to_i(16).to_f : Float::NAN
      end

      # Deterministic position of a trace id in [0, 1): every service decides the same for a trace.
      def trace_hash(trace_id)
        hex = trace_id.length == 16 ? trace_id.unpack1('H*') : trace_id
        # The low 52 bits of the (random) trace id; exact in a double.
        parse_hex_prefix(hex[-13..]) / 2**52
      end

      # Math.round: halves round up.
      def js_round(x)
        (x + 0.5).floor
      end

      # Marked as an error, or failed by its step's failWhen rules.
      def error?(s)
        s.status.code == OpenTelemetry::Trace::Status::ERROR || Flows.failed_by_rule?(s.respond_to?(:context) ? s.context.span_id : s.span_id)
      end

      def duration_ms(s)
        (s.end_timestamp - s.start_timestamp) / 1e6
      end

      # The keep/drop decision for one trace. A nil policy means no config yet: keep everything.
      def decide(trace_id, spans, root, policy, rate)
        return Decision.new(true, 'sampled', 1) unless policy

        t = policy['traces']
        errored = spans.any? { |s| error?(s) }
        return errored ? Decision.new(true, 'error', 1) : DROP unless t['enabled']
        return Decision.new(true, 'error', 1) if errored && t['keepErrors']

        slow = t['keepSlowerThanMs']
        return Decision.new(true, 'slow', 1) if root && slow && duration_ms(root) > slow
        return Decision.new(true, 'sampled', [1, js_round(1.0 / rate)].max) if rate.positive? && trace_hash(trace_id) < rate

        DROP
      end

      AI_OPS = %w[execute_tool invoke_agent create_agent invoke_workflow].freeze
      AI_KINDS = %w[tool agent workflow].freeze

      # Spans of an AI run: model calls, and an agent's tool calls and agent spans. They are small and carry the AI
      # cost and the steps of an agent run, so each one is kept, at weight 1, whatever the trace's decision (same rule
      # in every SDK).
      def ai_span?(s)
        a = s.attributes || {}
        return true if [a['gen_ai.system'], a['gen_ai.provider.name'], a['gen_ai.tool.name'], a['ai.toolCall.name']].any? { |v| v.is_a?(String) && !v.empty? }

        AI_OPS.include?(a['gen_ai.operation.name']) || AI_KINDS.include?(a['traceloop.span.kind'])
      end

      # The decision for one span of a trace: the trace's, except that model calls are always kept at weight 1.
      def span_decision(s, d)
        return d unless ai_span?(s)

        Decision.new(true, d.keep ? d.reason : 'ai', 1)
      end

      # The span's data with a policy's attribute drop/redact (the default redaction without one) and the
      # decision's tags.
      def finalize(span, policy, d)
        data = span.to_span_data
        attrs = (data.attributes || {}).dup
        drop, redact = State.attribute_rules(policy) # the default redaction when there is no policy
        drop.each { |k| attrs.delete(k) }
        redact.each { |k| attrs[k] = '[redacted]' if attrs.key?(k) }
        attrs['SampleRate'] = d.sample_rate.to_s
        # With no config yet nothing was decided: no keep reason, so a collector with the config applies its rules.
        attrs.delete('flowhawk.keep_reason')
        attrs['flowhawk.keep_reason'] = d.reason || 'sampled' if policy
        out = data.dup
        out.attributes = attrs.freeze
        # A run its step's rules failed (failWhen) is exported as an error, so traces agree with the step metrics.
        if data.status.code != OpenTelemetry::Trace::Status::ERROR && Flows.failed_by_rule?(data.span_id)
          out.status = OpenTelemetry::Trace::Status.error("failed by the step's failWhen rule")
        end
        # Keep the dropped count (total - kept) as it was; the exporter derives it from these two.
        out.total_recorded_attributes = attrs.size + [(data.total_recorded_attributes || 0) - (data.attributes || {}).size, 0].max
        out
      end

      def local_root?(s)
        s.parent_span_id == OpenTelemetry::Trace::INVALID_SPAN_ID || s.to_span_data.parent_span_is_remote
      end
    end

    def initialize(nxt, config: nil, sweep: true, max_traces: 5000, max_spans_per_trace: 500, max_age_ms: 30_000)
      @next = nxt
      @config = config || -> { State.config }
      @max_traces = max_traces
      @max_spans = max_spans_per_trace
      @max_age = max_age_ms / 1000.0
      @pending = {} # trace id -> [first_at, spans]; hashes keep insertion order
      @decided = {} # trace id -> [decision, flow, at], for spans that end after their root (kept briefly)
      @lock = Monitor.new
      @stopped = false
      @sweeper = Thread.new { sweep_loop } if sweep
    end

    def on_start(span, parent_context)
      @next.on_start(span, parent_context)
    end

    def on_finish(span)
      out = []
      @lock.synchronize do
        tid = span.context.trace_id
        late = @decided[tid]
        if late
          out << [[span], late[0], late[1]]
        else
          p = @pending[tid]
          unless p
            out << settle(@pending.first[0], nil) if @pending.size >= @max_traces
            p = @pending[tid] = [now, []]
          end
          p[1] << span
          root = self.class.local_root?(span)
          out << settle(tid, root ? span : nil) if root || p[1].size >= @max_spans
        end
      end
      out.each { |spans, d, flow| emit(spans, d, flow) }
    end

    # Number of traces currently buffered (tests).
    def buffered
      @lock.synchronize { @pending.size }
    end

    def sweep
      t = now
      out = []
      @lock.synchronize do
        @pending.select { |_, p| t - p[0] > @max_age }.each_key { |tid| out << settle(tid, nil) }
        @decided.delete_if { |_, x| t - x[2] > @max_age }
      end
      out.each { |spans, d, flow| emit(spans, d, flow) }
    end

    def force_flush(timeout: nil)
      settle_all
      @next.force_flush(timeout: timeout)
    end

    def shutdown(timeout: nil)
      @stopped = true
      @sweeper&.wakeup
      settle_all
      @next.shutdown(timeout: timeout)
    end

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def settle(tid, root)
      p = @pending.delete(tid)
      cfg = @config.call
      src = root || p[1].find { |s| (s.attributes || {})[FLOW] }
      flow = src && (src.attributes || {})[FLOW]
      flow = nil unless flow.is_a?(String)
      d = self.class.decide(tid, p[1], root, State.policy_for(flow, cfg), State.rate_for(flow, cfg))
      @decided[tid] = [d, flow, now]
      @decided.shift if @decided.size > @max_traces * 4
      [p[1], d, flow]
    end

    def emit(spans, d, flow)
      policy = State.policy_for(flow, @config.call)
      spans.each do |s|
        sd = self.class.span_decision(s, d)
        unless sd.keep
          State.dropped += 1
          next
        end
        State.kept += 1
        @next.on_finish(FinalSpan.new(s, self.class.finalize(s, policy, sd)))
      end
    end

    def settle_all
      out = @lock.synchronize { @pending.keys.map { |t| settle(t, nil) } }
      out.each { |spans, d, flow| emit(spans, d, flow) }
    end

    def sweep_loop
      until @stopped
        sleep 1
        begin
          sweep
        rescue StandardError
          nil # never take the host app down
        end
      end
    end
  end
end
