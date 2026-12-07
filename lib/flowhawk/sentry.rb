# frozen_string_literal: true

module Flowhawk
  # Continues traces started by Sentry's SDKs (the mobile SDKs, or a web app on @sentry/browser), which send
  # "sentry-trace: <trace id>-<span id>[-<sampled>]" instead of W3C traceparent. The trace ids are the same 32-hex
  # ids the server stores for Sentry events, so the phone's transaction and this service's spans join. List it
  # before TraceContext so a traceparent sent too wins. The parent always counts as sampled: Flowhawk's sampling
  # decides what is kept, not the app's tracesSampleRate. It injects nothing (outgoing calls carry traceparent).
  class SentryTracePropagator
    SENTRY_TRACE = /\A([0-9a-f]{32})-([0-9a-f]{16})(?:-([01]))?\z/

    # [trace id, span id] of a sentry-trace header, or nil (pinned by packages/schema/sentry-trace-vectors.json).
    def self.parse(header)
      m = SENTRY_TRACE.match(header.to_s.strip.downcase)
      return nil if m.nil? || m[1].match?(/\A0+\z/) || m[2].match?(/\A0+\z/)

      [m[1], m[2]]
    end

    def inject(carrier, context: OpenTelemetry::Context.current, setter: OpenTelemetry::Context::Propagation.text_map_setter); end

    def extract(carrier, context: OpenTelemetry::Context.current, getter: OpenTelemetry::Context::Propagation.text_map_getter)
      ids = self.class.parse(getter.get(carrier, 'sentry-trace'))
      return context if ids.nil?

      sc = OpenTelemetry::Trace::SpanContext.new(
        trace_id: [ids[0]].pack('H*'), span_id: [ids[1]].pack('H*'),
        trace_flags: OpenTelemetry::Trace::TraceFlags::SAMPLED, remote: true
      )
      OpenTelemetry::Trace.context_with_span(OpenTelemetry::Trace.non_recording_span(sc), parent_context: context)
    end

    def fields
      []
    end
  end
end
