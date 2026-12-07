# frozen_string_literal: true

# LLM calls as OpenTelemetry gen_ai CLIENT spans. Prompts and completions are recorded only when the flow's policy
# turns on llm.capturePrompts (off by default and before any config).
#
#   Flowhawk.trace_llm(system: 'anthropic', model: 'claude-haiku-5-5', input: prompt) do |call|
#     reply = client.messages.create(...)
#     call.record(output: text, input_tokens: 12, output_tokens: 40, finish_reason: 'end_turn')
#     reply
#   end
module Flowhawk
  class LlmCall
    attr_reader :span

    def initialize(system:, model:, operation: 'chat', input: nil, max_tokens: nil, temperature: nil)
      @model = model
      fs = Flows.of_context
      p = State.policy_for(fs&.flow)
      @capture = p ? p.dig('llm', 'capturePrompts') == true : false
      attrs = { 'gen_ai.system' => system, 'gen_ai.request.model' => model, 'gen_ai.operation.name' => operation }
      attrs['gen_ai.request.max_tokens'] = max_tokens unless max_tokens.nil?
      attrs['gen_ai.request.temperature'] = temperature unless temperature.nil?
      attrs['gen_ai.prompt'] = input if @capture && !input.nil?
      @span = OpenTelemetry.tracer_provider.tracer(SDK_SCOPE).start_span("#{operation} #{model}", kind: :client, attributes: attrs)
    end

    # Records the response on the span (the completion only with capturePrompts).
    def record(output: nil, response_model: nil, input_tokens: nil, output_tokens: nil, finish_reason: nil)
      @response_model = response_model if response_model
      @span.set_attribute('gen_ai.usage.input_tokens', input_tokens) unless input_tokens.nil?
      @span.set_attribute('gen_ai.usage.output_tokens', output_tokens) unless output_tokens.nil?
      @span.set_attribute('gen_ai.response.finish_reasons', [finish_reason]) if finish_reason
      @span.set_attribute('gen_ai.completion', output) if @capture && !output.nil?
    end

    # Runs the block with the span current and ends it; an exception marks it as an error and propagates.
    def run
      OpenTelemetry::Trace.with_span(@span) { yield self }.tap { @span.set_attribute('gen_ai.response.model', @response_model || @model) }
    rescue Exception => e # rubocop:disable Lint/RescueException
      @span.set_attribute('error.type', e.class.name.split('::').last)
      @span.record_exception(e)
      @span.status = OpenTelemetry::Trace::Status.error(e.message)
      raise
    ensure
      @span.finish
    end
  end
end
