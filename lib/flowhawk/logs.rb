# frozen_string_literal: true

# Log records filtered and tagged by the flow's collection policy: records below the flow's level are dropped,
# the rest get business.flow/business.step and the policy's attribute drop/redact (the default redaction without
# a policy). Wraps the export processor, so it applies to whatever reaches the logger provider: Ruby's Logger
# through opentelemetry-instrumentation-logger, Rails.logger, or Flowhawk.logger.
module Flowhawk
  class PolicyLogProcessor
    RANK = { 'debug' => 0, 'info' => 1, 'warn' => 2, 'error' => 3 }.freeze

    # The policy level of an OpenTelemetry severity number (or, without one, of the severity text).
    def self.level_of(number, text)
      if number
        return 'debug' if number < 9
        return 'info' if number < 13
        return 'warn' if number < 17

        return 'error'
      end
      case text.to_s.upcase
      when 'DEBUG', 'TRACE' then 'debug'
      when 'WARN', 'WARNING' then 'warn'
      when 'ERROR', 'FATAL', 'UNKNOWN' then 'error'
      else 'info'
      end
    end

    # No config yet: everything goes out (still with the default redaction).
    def self.allowed?(level, policy)
      !policy || (policy['logs']['enabled'] && RANK[level] >= RANK[policy['logs']['level']])
    end

    def initialize(nxt)
      @next = nxt
    end

    def on_emit(record, context)
      begin
        fs = (record.span_id && Flows.of_span_id(record.span_id)) || Flows.of_context(context || OpenTelemetry::Context.current)
        p = State.policy_for(fs&.flow)
        return unless self.class.allowed?(self.class.level_of(record.severity_number, record.severity_text), p)

        attrs = (record.attributes || {}).dup
        if fs
          attrs[FLOW] = fs.flow
          attrs[STEP] = fs.step
        end
        drop, redact = State.attribute_rules(p) # the default redaction when there is no policy
        drop.each { |k| attrs.delete(k) }
        redact.each { |k| attrs[k] = '[redacted]' if attrs.key?(k) }
        record.attributes = attrs
      rescue StandardError
        nil # never lose a log to a bug here
      end
      @next.on_emit(record, context)
    end

    def force_flush(timeout: nil)
      @next.force_flush(timeout: timeout)
    end

    def shutdown(timeout: nil)
      @next.shutdown(timeout: timeout)
    end
  end

  # Flowhawk.logger.info('message', 'attr' => 1): records correlated with the active span and its flow. An
  # exception among the attributes of a warn or error (Flowhawk.logger.error('charge failed', 'err' => e)) is sent as
  # exception.type, exception.message and exception.stacktrace, so it shows in Issues.
  class Logger
    SEVERITY = { 'debug' => 5, 'info' => 9, 'warn' => 13, 'error' => 17 }.freeze

    def self.exception_attributes(error)
      { 'exception.type' => error.class.name.to_s, 'exception.message' => error.message.to_s,
        'exception.stacktrace' => ["#{error.class}: #{error.message}", *(error.backtrace || [])].join("\n") }
    end

    %w[debug info warn error].each do |level|
      define_method(level) do |message, attrs = {}|
        attrs = attrs.transform_keys(&:to_s)
        error = attrs.values.find { |v| v.is_a?(Exception) }
        attrs = attrs.reject { |_, v| v.is_a?(Exception) }
        attrs = attrs.merge(Logger.exception_attributes(error)) if error && %w[warn error].include?(level)
        OpenTelemetry.logger_provider.logger(name: SDK_SCOPE).on_emit(severity_text: level.upcase, severity_number: SEVERITY[level],
                                                                       body: message, attributes: attrs)
      rescue StandardError
        nil # logging must never break the host app
      end
    end
  end
end
