# frozen_string_literal: true

# Matching spans to business steps: a line-for-line port of packages/schema/src/match.ts, so a Ruby service tags
# the same spans as a Node one.
module Flowhawk
  # Facts about a span for matching; path is the request path without query string.
  SpanFacts = Struct.new(:service, :method, :path, :span_name, :queue, :attributes, keyword_init: true)
  FlowStep = Struct.new(:flow, :step)

  module Match
    # The characters JavaScript's /[.*+?^${}()|[\]\\]/g escapes.
    JS_SPECIAL = /[.*+?^${}()|\[\]\\]/
    @routes = {}
    @lock = Mutex.new

    module_function

    def compile_route(route)
      @lock.synchronize do
        @routes[route] ||= begin
          parts = route.strip.split
          parts = [''] if parts.empty?
          method = parts.length > 1 ? parts[0].upcase : nil
          path = parts.length > 1 ? parts[1] : parts[0]
          pattern = path.split('/', -1).map do |seg|
            if seg.start_with?(':') then '[^/]+'
            elsif seg == '*' then '.*'
            else seg.gsub(JS_SPECIAL) { |c| "\\#{c}" }
            end
          end.join('/')
          # JS `^...$` without flags; \A and \z so a trailing newline never matches.
          [method, Regexp.new("\\A(?:#{pattern}/?)\\z")]
        end
      end
    end

    def matches?(m, f)
      return false if m['service'] && !m['service'].empty? && m['service'] != f.service

      if m['route'] && !m['route'].empty?
        return false if f.path.nil? || f.path.empty?

        method, rx = compile_route(m['route'])
        return false if method && f.method&.upcase != method
        return false unless rx.match?(f.path)
      end
      return false if m['spanName'] && !m['spanName'].empty? && m['spanName'] != f.span_name
      return false if m['queue'] && !m['queue'].empty? && m['queue'] != f.queue
      (m['where'] || {}).each { |k, v| return false unless glob_match?(v, (f.attributes || {})[k]) }

      true
    end

    # `*` is any characters (`"*"` alone: the attribute is set); everything else matches itself.
    def glob_match?(pattern, value)
      return false if value.nil? || value.empty?
      return pattern == value unless pattern.include?('*')

      @glob_cache ||= {}
      rx = @glob_cache[pattern] ||= Regexp.new("\\A#{pattern.split('*', -1).map { |p| Regexp.escape(p) }.join('.*')}\\z", Regexp::MULTILINE)
      rx.match?(value)
    end

    # stepFailed in packages/schema/src/match.ts: a run fails when its entry span is an error, or when one of its step's
    # failWhen rules (all of a rule's attributes, matched like where) matches the attributes it ended with.
    def step_failed?(business_map, fs, attrs, error)
      return true if error

      (business_map['flows'] || []).each do |flow|
        next unless flow['id'] == fs.flow

        flow['steps'].each do |step|
          next unless step['id'] == fs.step

          (step['failWhen'] || []).each do |rule|
            return true if !rule.empty? && rule.all? { |k, v| glob_match?(v, attrs[k]) }
          end
        end
      end
      false
    end

    # A match with no route and no queue can start a step on a span inside a request.
    def inner_match?(m)
      (m['route'].nil? || m['route'].empty?) && (m['queue'].nil? || m['queue'].empty?)
    end

    # inner: only span name and where matches count (a span inside a request).
    def match_step(business_map, f, inner = false)
      (business_map['flows'] || []).each do |flow|
        flow['steps'].each do |step|
          return FlowStep.new(flow['id'], step['id']) if step['match'].any? { |m| (!inner || inner_match?(m)) && matches?(m, f) }
        end
      end
      nil
    end

    # Which matches a span that inherits no flow may take: :all for a server, a consumer or a root internal span;
    # :inner (span name and where only) for an internal span inside a request; :none for client and producer spans.
    # Same rule in every SDK and the collector (packages/schema/match-vectors.json).
    def entry_match(kind, has_parent)
      case kind.to_s
      when 'server', 'consumer' then 'all'
      when 'internal' then has_parent ? 'inner' : 'all'
      else 'none'
      end
    end

    # The step a span that inherits a flow moves on to: a server request or queue consumer whose own match is another
    # step of the same flow; nil otherwise. The caller's flow wins over a match in another flow; the inherited step
    # stays where it is. Same rule in every SDK and the collector (packages/schema/match-vectors.json).
    def handoff_step(business_map, inherited, kind, f)
      return nil unless %w[server consumer].include?(kind.to_s)

      flow = (business_map['flows'] || []).find { |x| x['id'] == inherited.flow }
      step = flow && flow['steps'].find { |s| s['match'].any? { |m| matches?(m, f) } }
      step && step['id'] != inherited.step ? FlowStep.new(inherited.flow, step['id']) : nil
    end

    # The flow start a span carries on: whole epoch milliseconds, else nil (missing, garbled or more than a minute ahead).
    def parse_flow_start(value, now_ms)
      return nil unless value.is_a?(String) && value.match?(/\A\d{1,15}\z/)

      n = value.to_i
      n.positive? && n <= now_ms + 60_000 ? n : nil
    end

    # End-to-end time of a step entry that continued a flow, never negative (clock skew).
    def flow_elapsed_ms(start_ms, end_ms)
      [0, end_ms - start_ms].max
    end
  end
end
