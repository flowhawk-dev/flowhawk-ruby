# frozen_string_literal: true

# Parity tests with packages/sdk-node/src/sdk.test.ts, packages/sdk-python/tests/test_sdk.py and the Go, Java and
# .NET suites: the same hashes, sample rates, route cases and tagging rules.
require 'minitest/autorun'
require 'rack'
require 'socket'
require 'flowhawk'

class SdkTest < Minitest::Test
  MAP_JSON = {
    'flows' => [{ 'id' => 'checkout', 'name' => 'Checkout', 'criticality' => 'critical', 'steps' => [
      { 'id' => 'place-order', 'name' => 'Place order', 'match' => [{ 'route' => 'POST /checkout' }] },
      { 'id' => 'create-order', 'name' => 'Create order', 'match' => [{ 'service' => 'orders', 'route' => 'POST /orders' }] }
    ] }]
  }.freeze
  # defaultPolicy() from packages/schema/src/index.ts, for a critical and a background flow.
  CHECKOUT_POLICY = {
    'flow' => 'checkout', 'traces' => { 'enabled' => true, 'sampleRate' => 0.25, 'keepErrors' => true, 'keepSlowerThanMs' => 1000 },
    'logs' => { 'enabled' => true, 'level' => 'info' }, 'attributes' => { 'drop' => [], 'redact' => ['user.email', 'card.number'] }
  }.freeze
  BACKGROUND_POLICY = {
    'flow' => 'default', 'traces' => { 'enabled' => true, 'sampleRate' => 0, 'keepErrors' => true },
    'logs' => { 'enabled' => true, 'level' => 'warn' }, 'attributes' => { 'drop' => [], 'redact' => ['user.email'] }
  }.freeze
  LOW = '0af7651916cd43dd8000000000000001'
  HIGH = '0af7651916cd43ddffffffffffffffff'

  def teardown
    Flowhawk::State.applied = nil
    Flowhawk::Flows.clear
    Flowhawk::CodeLocation.skip = []
  end

  def config(extra = {})
    Flowhawk::Config.parse_remote_config({ 'map' => MAP_JSON, 'policies' => { 'checkout' => CHECKOUT_POLICY }, 'defaultPolicy' => BACKGROUND_POLICY }.merge(extra))
  end

  def apply(cfg)
    Flowhawk::State.applied = Flowhawk::Applied.new('h', cfg)
  end

  def parse(raw)
    Flowhawk::Config.parse_remote_config(raw)
  end

  FAKES = OpenTelemetry::SDK::Trace::TracerProvider.new.tracer('fakes')

  # A minimal ended span for the decision functions; parent: :none (a root), :local or :remote.
  def fake(trace_id, ms: 10, error: false, attrs: {}, parent: :none)
    sc = OpenTelemetry::Trace::SpanContext.new(trace_id: [trace_id].pack('H*'), span_id: OpenTelemetry::Trace.generate_span_id,
                                               trace_flags: OpenTelemetry::Trace::TraceFlags::SAMPLED, remote: parent != :local)
    ctx = OpenTelemetry::Trace.context_with_span(OpenTelemetry::Trace.non_recording_span(sc), parent_context: OpenTelemetry::Context.empty)
    start = Time.now
    s = FAKES.start_span('x', kind: :server, with_parent: ctx, attributes: { 'business.flow' => 'checkout' }.merge(attrs), start_timestamp: start)
    s.status = OpenTelemetry::Trace::Status.error('boom') if error
    s.finish(end_timestamp: start + (ms / 1000.0))
    s
  end

  def tags(span)
    (span.respond_to?(:to_span_data) ? span.to_span_data.attributes : span.attributes).transform_values(&:to_s)
  end

  # ---------- hash and tail decision ----------

  def test_trace_hash_matches_node
    {
      '0af7651916cd43dd8448eb211c80319c' => 0.5574046243010349,
      '4bf92f3577b34da6a3ce929d0e0e4736' => 0.9107943104795146,
      '00000000000000000000000000000001' => 2.220446049250313e-16,
      'ffffffffffffffffffffffffffffffff' => 0.9999999999999998,
      '5b8efff798038103d269b633813fc60c' => 0.6069827126306135,
      'a3ce929d0e0e47364bf92f3577b34da6' => 0.5740256000325217
    }.each do |id, expected|
      assert_equal expected, Flowhawk::TailSampler.trace_hash(id), id # exact
      assert_equal expected, Flowhawk::TailSampler.trace_hash([id].pack('H*')), id
    end
  end

  def test_decisions
    ts = Flowhawk::TailSampler
    p = config['policies']['checkout']
    e = fake(HIGH, error: true)
    assert_equal Flowhawk::Decision.new(true, 'error', 1), ts.decide(HIGH, [e], e, p, 0.25)
    slow = fake(HIGH, ms: 1500)
    assert_equal Flowhawk::Decision.new(true, 'slow', 1), ts.decide(HIGH, [slow], slow, p, 0.25)
    a = fake(LOW)
    b = fake(HIGH)
    assert_equal Flowhawk::Decision.new(true, 'sampled', 4), ts.decide(LOW, [a], a, p, 0.25)
    refute ts.decide(HIGH, [b], b, p, 0.25).keep
    assert ts.decide(HIGH, [b], b, nil, 1).keep # no config: keep everything
    off = parse('map' => { 'flows' => [] }, 'defaultPolicy' => { 'flow' => 'd', 'traces' => { 'enabled' => false, 'sampleRate' => 1 }, 'logs' => {} })['defaultPolicy']
    refute ts.decide(LOW, [a], a, off, 1).keep
    assert ts.decide(HIGH, [e], e, off, 1).keep
    no_keep = parse('map' => { 'flows' => [] }, 'defaultPolicy' => { 'flow' => 'd', 'traces' => { 'keepErrors' => false, 'sampleRate' => 0.25 }, 'logs' => {} })['defaultPolicy']
    refute ts.decide(HIGH, [e], nil, no_keep, 0.25).keep
  end

  # Math.max(1, Math.round(1 / rate)) from Node; 0.4 -> 2.5 rounds up.
  def test_sample_rate_is_js_round_of_inverse
    p = config['policies']['checkout']
    a = fake(LOW)
    { 0.3 => 3, 0.25 => 4, 0.1 => 10, 0.15 => 7, 0.4 => 3, 0.6 => 2, 0.07 => 14, 1.0 / 3 => 3, 0.0001 => 10_000, 1 => 1 }.each do |rate, expected|
      assert_equal expected, Flowhawk::TailSampler.decide(LOW, [a], a, p, rate).sample_rate, rate
    end
  end

  def test_agent_tool_and_agent_spans_kept_like_model_calls
    ts = Flowhawk::TailSampler
    p = config['policies']['checkout']
    dropped = ts.decide(HIGH, [fake(HIGH)], nil, p, 0.25)
    [{ 'gen_ai.operation.name' => 'execute_tool', 'gen_ai.tool.name' => 'lookup_order' }, { 'gen_ai.operation.name' => 'invoke_agent' },
     { 'traceloop.span.kind' => 'tool' }, { 'ai.toolCall.name' => 'search' }].each do |attrs|
      assert_equal Flowhawk::Decision.new(true, 'ai', 1), ts.span_decision(fake(HIGH, attrs: attrs), dropped), attrs.inspect
    end
    refute ts.span_decision(fake(HIGH, attrs: { 'traceloop.span.kind' => 'task' }), dropped).keep
  end

  def test_model_calls_kept_at_weight_1
    ts = Flowhawk::TailSampler
    p = config['policies']['checkout']
    ai = fake(HIGH, attrs: { 'gen_ai.system' => 'anthropic' })
    plain = fake(HIGH)
    dropped = ts.decide(HIGH, [ai, plain], nil, p, 0.25)
    refute dropped.keep
    assert_equal Flowhawk::Decision.new(true, 'ai', 1), ts.span_decision(ai, dropped)
    refute ts.span_decision(plain, dropped).keep
    sampled = ts.decide(LOW, [fake(LOW)], nil, p, 0.25)
    assert_equal Flowhawk::Decision.new(true, 'sampled', 1), ts.span_decision(fake(LOW, attrs: { 'gen_ai.provider.name' => 'openai' }), sampled)
  end

  def test_boost_raises_rate_until_expiry
    c = config('boosts' => { 'checkout' => { 'rate' => 1, 'until' => '2099-01-01T00:00:00.000Z' }, 'x' => { 'rate' => 1, 'until' => '2000-01-01T00:00:00Z' } })
    assert_equal 1, Flowhawk::State.rate_for('checkout', c)
    assert_equal 0, Flowhawk::State.rate_for('x', c) # expired boost; the default (background) policy's rate
    assert_equal 0.25, Flowhawk::State.rate_for('checkout', config)
  end

  def test_finalize_drops_redacts_and_tags
    p = parse('map' => { 'flows' => [] }, 'defaultPolicy' => { 'flow' => 'd', 'traces' => { 'sampleRate' => 1 }, 'logs' => {},
                                                               'attributes' => { 'drop' => ['secret'], 'redact' => ['user.email'] } })['defaultPolicy']
    s = fake(LOW, attrs: { 'user.email' => 'a@b.c', 'secret' => 'x', 'keep' => 'y' })
    t = Flowhawk::TailSampler.finalize(s, p, Flowhawk::Decision.new(true, 'sampled', 4)).attributes
    assert_equal '[redacted]', t['user.email']
    refute t.key?('secret')
    assert_equal 'y', t['keep']
    assert_equal '4', t['SampleRate']
    assert_equal 'sampled', t['flowhawk.keep_reason']
    # no config yet: nothing was decided, so no keep reason and a collector applies its rules
    early = Flowhawk::TailSampler.finalize(fake(LOW), nil, Flowhawk::Decision.new(true, 'sampled', 1)).attributes
    assert_equal '1', early['SampleRate']
    refute early.key?('flowhawk.keep_reason')
    out = Flowhawk::TailSampler.finalize(s, p, Flowhawk::Decision.new(true, 'sampled', 4))
    assert_equal 0, out.total_recorded_attributes - out.attributes.size # the exporter's dropped_attributes_count
  end

  class Collect
    attr_reader :out

    def initialize
      @out = []
    end

    def on_start(_span, _ctx); end

    def on_finish(span)
      @out << span
    end

    def force_flush(timeout: nil) = 0
    def shutdown(timeout: nil) = 0
  end

  SECRETS = { 'user.email' => 'a@b.c', 'card.number' => '4242424242424242', 'http.request.header.authorization' => 'Bearer s3cret', 'http.request.header.cookie' => 'sid=s3cret', 'http.response.header.set-cookie' => 'sid=s3cret', 'http.request.header.x-api-key' => 's3cret', 'keep' => 'y' }.freeze

  def assert_redacted(attrs)
    Flowhawk::State::DEFAULT_REDACT_ATTRIBUTES.each { |k| assert_equal '[redacted]', attrs[k], k }
    assert_equal 'y', attrs['keep']
  end

  # Redaction fails closed: with no policy loaded (before the first config, or dropped as stale) spans and logs
  # still get the default redaction.
  def test_no_policy_loaded_still_redacts_spans_and_logs
    assert_equal ['user.email', 'card.number', 'http.request.header.authorization', 'http.request.header.cookie', 'http.response.header.set-cookie', 'http.request.header.x-api-key'], Flowhawk::State::DEFAULT_REDACT_ATTRIBUTES
    assert_redacted Flowhawk::TailSampler.finalize(fake(HIGH, attrs: SECRETS), nil, Flowhawk::Decision.new(true, 'sampled', 1)).attributes

    nxt = Collect.new
    ts = Flowhawk::TailSampler.new(nxt, config: -> {}, sweep: false)
    ts.on_finish(fake(HIGH, attrs: SECRETS))
    assert_equal 1, nxt.out.size # no config keeps everything
    assert_redacted tags(nxt.out[0])

    logs = Collect.new
    def logs.on_emit(record, _ctx) = @out << record
    lp = OpenTelemetry::SDK::Logs::LoggerProvider.new
    lp.add_log_record_processor(Flowhawk::PolicyLogProcessor.new(logs))
    lp.logger(name: 't').on_emit(severity_text: 'INFO', severity_number: 9, body: 'checkout started', attributes: SECRETS.dup)
    assert_equal 1, logs.out.size
    assert_redacted logs.out[0].attributes
  end

  def test_tail_sampler_buffers_until_local_root
    cfg = config
    nxt = Collect.new
    ts = Flowhawk::TailSampler.new(nxt, config: -> { cfg }, sweep: false)
    ts.on_finish(fake(HIGH, error: true, parent: :local)) # local child, errored
    assert_empty nxt.out
    assert_equal 1, ts.buffered
    ts.on_finish(fake(HIGH)) # root
    assert_equal 2, nxt.out.size
    nxt.out.each { |s| assert_equal 'error', tags(s)['flowhawk.keep_reason'] }
    ts.on_finish(fake(HIGH, parent: :local)) # late span follows the decision
    assert_equal 3, nxt.out.size
  end

  # ---------- route matching ----------

  ROUTE_CASES = [
    ['POST /checkout', 'POST', '/checkout', true],
    ['POST /checkout', 'post', '/checkout/', true],
    ['POST /checkout', 'GET', '/checkout', false],
    ['GET /products/:id', 'GET', '/products/p1', true],
    ['GET /products/:id', 'GET', '/products/p1/x', false],
    ['GET /products/:id', 'GET', '/products/', false],
    ['/files/*', 'PUT', '/files/a/b/c', true],
    ['/files/*', 'PUT', '/files/', true],
    ['GET /a.b', 'GET', '/aXb', false],
    ['GET /a.b', 'GET', '/a.b', true],
    ['  get   /x  ', 'GET', '/x', true],
    ['/x', nil, '/x', true],
    ['GET /x', nil, '/x', false],
    ['GET /x', 'GET', nil, false],
    ['GET /x', 'GET', '', false],
    ['GET /(a)', 'GET', '/(a)', true],
    ['GET /orders/:id/items', 'GET', '/orders/42/items', true],
    ['GET /', 'GET', '/', true],
    ['GET /', 'GET', '', false]
  ].freeze

  def test_route_matching_parity
    # matches({route}, {service: "web", method, path}) from packages/schema/src/match.ts
    ROUTE_CASES.each do |route, method, path, expected|
      assert_equal expected, Flowhawk::Match.matches?({ 'route' => route }, Flowhawk::SpanFacts.new(service: 'web', method: method, path: path)), [route, method, path].inspect
    end
  end

  def test_match_step_service_and_span_name
    m = config['map']
    assert_nil Flowhawk::Match.match_step(m, Flowhawk::SpanFacts.new(service: 'web', method: 'POST', path: '/orders'))
    assert_equal Flowhawk::FlowStep.new('checkout', 'create-order'), Flowhawk::Match.match_step(m, Flowhawk::SpanFacts.new(service: 'orders', method: 'POST', path: '/orders'))
    p = Flowhawk::Config.parse_map('flows' => [{ 'id' => 'p', 'name' => 'P', 'criticality' => 'critical', 'steps' => [
                                      { 'id' => 'b', 'name' => 'B', 'match' => [{ 'service' => 'payments', 'spanName' => 'payout.batch' }] }
                                    ] }])
    assert_equal 'b', Flowhawk::Match.match_step(p, Flowhawk::SpanFacts.new(service: 'payments', span_name: 'payout.batch')).step
  end

  # ---------- remote config ----------

  def test_parse_remote_config_fills_defaults_and_rejects_invalid
    raw = { 'map' => MAP_JSON, 'policies' => { 'checkout' => { 'flow' => 'checkout', 'traces' => { 'sampleRate' => 0.5 }, 'logs' => {} } },
            'defaultPolicy' => { 'flow' => 'default', 'traces' => { 'sampleRate' => 0 }, 'logs' => { 'level' => 'warn' } } }
    c = parse(raw)
    p = c['policies']['checkout']
    assert_equal({ 'enabled' => true, 'sampleRate' => 0.5, 'keepErrors' => true }, p['traces'])
    assert_equal({ 'enabled' => true, 'level' => 'info' }, p['logs'])
    assert_equal({ 'enabled' => true, 'custom' => true }, p['metrics'])
    assert_equal({ 'drop' => [], 'redact' => [] }, p['attributes'])
    refute p['llm']['capturePrompts']
    assert_empty c['boosts']
    assert_equal 'standard', c['metrics']['runtime']
    flow = { 'id' => 'checkout', 'name' => 'C', 'criticality' => 'critical', 'steps' => [{ 'id' => 's', 'name' => 'S', 'match' => [{ 'route' => '/x' }] }] }
    dp = { 'defaultPolicy' => { 'flow' => 'd', 'traces' => { 'sampleRate' => 0 }, 'logs' => {} } }
    bad_rate = Marshal.load(Marshal.dump(raw))
    bad_rate['defaultPolicy']['traces']['sampleRate'] = 2
    bad_id = Marshal.load(Marshal.dump(raw))
    bad_id['policies']['checkout']['flow'] = 'Bad_Id'
    [
      bad_rate,
      { 'map' => { 'flows' => [flow, flow] } }.merge(dp),
      { 'map' => { 'flows' => [{ 'id' => 'c', 'name' => 'C', 'criticality' => 'critical', 'steps' => [{ 'id' => 's', 'name' => 'S', 'match' => [{ 'service' => 'web' }] }] }] } }.merge(dp),
      bad_id,
      { 'map' => { 'flows' => [] }, 'defaultPolicy' => { 'flow' => 'd', 'traces' => { 'sampleRate' => 1 }, 'logs' => {} }, 'metrics' => { 'runtime' => 'loud' } },
      'not an object'
    ].each { |bad| assert_raises(Flowhawk::ConfigError) { parse(bad) } }
  end

  # ---------- tagging, propagation, logs, llm ----------

  def provider(service = 'web', instruments = nil, exp = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new)
    tp = OpenTelemetry::SDK::Trace::TracerProvider.new
    tp.add_span_processor(Flowhawk::FlowTagger.new(service, -> { instruments }))
    tp.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(exp))
    [tp, exp]
  end

  def flow_of(span)
    a = span.attributes
    [a['business.flow'], a['business.step'], a['business.entry']]
  end

  def server(tracer, method_key, method, path_key, path, parent: OpenTelemetry::Context.empty)
    tracer.start_span('POST', kind: :server, with_parent: parent, attributes: { method_key => method, path_key => path })
  end

  def test_set_customer_and_record_error_reach_the_request_span_from_a_child
    apply(config)
    tp, exp = provider
    t = tp.tracer('t')
    # Outside a request there is nothing to name.
    refute Flowhawk.set_customer('u1')
    refute Flowhawk.record_error(StandardError.new('x'))
    root = server(t, 'http.method', 'POST', 'http.target', '/checkout')
    OpenTelemetry::Trace.with_span(root) do
      child = t.start_span('handler')
      OpenTelemetry::Trace.with_span(child) do
        refute Flowhawk.set_customer('  ')
        assert Flowhawk.set_customer(42)
        assert Flowhawk.record_error(StandardError.new('card declined'))
        refute Flowhawk.record_error('not an exception')
      end
      child.finish
    end
    root.finish
    done = exp.finished_spans
    assert_equal %w[42 42], done.map { |s| s.attributes['user.id'] }
    req = done.find { |s| s.name != 'handler' }
    assert_equal 'true', req.attributes['business.entry']
    assert_equal OpenTelemetry::Trace::Status::ERROR, req.status.code
    assert_equal ['card declined'], req.events.map { |e| e.attributes['exception.message'] }
    # The request ended: its span is no longer held.
    assert_equal 0, Flowhawk::Flows.held_requests
  end

  def test_flow_tagging_entry_parent_and_baggage
    apply(config)
    tp, exp = provider
    t = tp.tracer('t')
    root = server(t, 'http.method', 'POST', 'http.target', '/checkout?x=1')
    carrier = {}
    OpenTelemetry::Trace.with_span(root) do
      child = t.start_span('db', kind: :client)
      OpenTelemetry::Trace.with_span(child) { Flowhawk::BusinessBaggagePropagator.new.inject(carrier) }
      child.finish
    end
    root.finish
    assert_includes carrier['baggage'].to_s, 'business.flow=checkout'
    assert_match(/business\.flow\.start=\d+/, carrier['baggage'].to_s)
    # Downstream service: a SERVER span inherits checkout via baggage and matches the flow's next step, so it enters
    # create-order and keeps the flow's start time; a gateway that matches the step it inherited stays in it.
    start = ((Time.now.to_f * 1000).to_i - 1500).to_s
    ctx = flow_baggage('checkout', 'place-order', start)
    orders, = provider('orders', nil, exp)
    remote = server(orders.tracer('t'), 'http.request.method', 'POST', 'url.path', '/orders', parent: ctx)
    out = {}
    OpenTelemetry::Trace.with_span(remote) { Flowhawk::BusinessBaggagePropagator.new.inject(out) }
    assert_includes out['baggage'], 'business.step=create-order'
    assert_includes out['baggage'], "business.flow.start=#{start}"
    remote.finish
    server(t, 'http.request.method', 'POST', 'url.path', '/checkout', parent: ctx).finish
    spans = exp.finished_spans
    assert_equal ['checkout', 'place-order', nil], flow_of(spans[0])
    assert_equal %w[checkout place-order true], flow_of(spans[1])
    assert_equal %w[checkout create-order true], flow_of(spans[2])
    assert_equal ['checkout', 'place-order', nil], flow_of(spans[3])
  end

  # A context carrying a flow's baggage as an upstream service sends it (start nil leaves it out).
  def flow_baggage(flow, step, start)
    remote = OpenTelemetry::Trace::SpanContext.new(remote: true, trace_flags: OpenTelemetry::Trace::TraceFlags::SAMPLED)
    ctx = OpenTelemetry::Trace.context_with_span(OpenTelemetry::Trace.non_recording_span(remote), parent_context: OpenTelemetry::Context.empty)
    ctx = OpenTelemetry::Baggage.set_value('business.flow', flow, context: ctx)
    ctx = OpenTelemetry::Baggage.set_value('business.step', step, context: ctx)
    start ? OpenTelemetry::Baggage.set_value('business.flow.start', start, context: ctx) : ctx
  end

  # Same cases in every SDK and the collector: a consumer and a root internal span enter steps; a nested internal or a client span doesn't.
  JOBS_MAP = {
    'flows' => [{ 'id' => 'fulfilment', 'name' => 'Fulfilment', 'criticality' => 'important', 'steps' => [
      { 'id' => 'ship', 'name' => 'Ship', 'match' => [{ 'queue' => 'orders.paid' }] },
      { 'id' => 'export', 'name' => 'Export', 'match' => [{ 'spanName' => 'export-orders' }] }
    ] }]
  }.freeze

  def test_flow_tagging_consumers_and_root_internal_spans_are_entries
    apply(config('map' => JOBS_MAP))
    tp, exp = provider
    t = tp.tracer('t')
    empty = OpenTelemetry::Context.empty
    t.start_span('orders.paid process', kind: :consumer, attributes: { 'messaging.destination.name' => 'orders.paid' }, with_parent: empty).finish
    t.start_span('export-orders', kind: :internal, with_parent: empty).finish
    main = t.start_span('main', kind: :internal, with_parent: empty)
    t.start_span('export-orders', kind: :internal, with_parent: OpenTelemetry::Trace.context_with_span(main, parent_context: empty)).finish
    main.finish
    t.start_span('export-orders', kind: :client, with_parent: empty).finish
    got = exp.finished_spans.map { |s| [s.name, s.attributes['business.step'], s.attributes['business.entry']] }
    assert_equal [
      ['orders.paid process', 'ship', 'true'],
      %w[export-orders export true],
      %w[export-orders export true],
      ['main', nil, nil],
      ['export-orders', nil, nil]
    ], got
  end

  def test_nothing_matched_before_config
    tp, exp = provider
    server(tp.tracer('t'), 'http.method', 'POST', 'http.target', '/checkout').finish
    assert_nil exp.finished_spans[0].attributes['business.flow']
  end

  def test_log_policy_level_and_redaction
    apply(config)
    logs = Collect.new
    def logs.on_emit(record, _ctx) = @out << record
    lp = OpenTelemetry::SDK::Logs::LoggerProvider.new
    lp.add_log_record_processor(Flowhawk::PolicyLogProcessor.new(logs))
    log = lp.logger(name: 't')
    tp, = provider
    root = server(tp.tracer('t'), 'http.method', 'POST', 'http.target', '/checkout')
    OpenTelemetry::Trace.with_span(root) do
      log.on_emit(severity_text: 'DEBUG', severity_number: 5, body: 'dropped') # checkout logs at info
      log.on_emit(severity_text: 'INFO', severity_number: 9, body: 'kept', attributes: { 'user.email' => 'a@b.c' })
    end
    root.finish
    log.on_emit(severity_text: 'INFO', body: 'unmatched', context: OpenTelemetry::Context.empty) # the default policy logs at warn
    log.on_emit(severity_text: 'WARN', body: 'warned', context: OpenTelemetry::Context.empty)
    assert_equal %w[kept warned], logs.out.map(&:body)
    assert_equal 'checkout', logs.out[0].attributes['business.flow']
    assert_equal '[redacted]', logs.out[0].attributes['user.email']
  end

  def with_logs
    logs = Collect.new
    def logs.on_emit(record, _ctx) = @out << record
    lp = OpenTelemetry::SDK::Logs::LoggerProvider.new
    lp.add_log_record_processor(Flowhawk::PolicyLogProcessor.new(logs))
    prev = OpenTelemetry.logger_provider
    OpenTelemetry.logger_provider = lp
    yield
    logs.out
  ensure
    OpenTelemetry.logger_provider = prev
  end

  def test_uncaught_exception_is_a_fatal_log_and_a_normal_exit_is_not
    out = with_logs do
      raise ArgumentError, 'bad order'
    rescue ArgumentError => e
      Flowhawk.report_uncaught(e)
      Flowhawk.report_uncaught(SystemExit.new(0))
      Flowhawk.report_uncaught(Interrupt.new)
    end
    assert_equal 1, out.size
    r = out[0]
    assert_equal 'FATAL', r.severity_text
    assert_equal 21, r.severity_number
    assert_equal 'ArgumentError', r.attributes['exception.type']
    assert_equal 'bad order', r.attributes['exception.message']
    assert_equal 'uncaught exception', r.attributes['error.mechanism']
    assert_includes r.attributes['exception.stacktrace'], 'sdk_test.rb'
  end

  def test_logged_errors_carry_their_stack_at_warn_and_error_only
    out = with_logs do
      raise IOError, 'card declined'
    rescue IOError => e
      Flowhawk.logger.error('charge failed', 'err' => e, 'order' => 7)
      Flowhawk.logger.warn('retrying', err: e)
      Flowhawk.logger.info('noted', 'err' => e)
    end
    assert_equal ['charge failed', 'retrying', 'noted'], out.map(&:body)
    assert_equal 'IOError', out[0].attributes['exception.type']
    assert_equal 'card declined', out[0].attributes['exception.message']
    assert_equal 7, out[0].attributes['order']
    refute out[0].attributes.key?('err')
    assert_equal 'IOError', out[1].attributes['exception.type']
    assert_nil out[2].attributes['exception.type']
  end

  def test_trace_llm_capture_only_with_policy
    tp, exp = provider
    prev = OpenTelemetry.tracer_provider
    OpenTelemetry.tracer_provider = tp
    apply(config)
    Flowhawk.trace_llm(system: 'anthropic', model: 'claude-haiku-5-5', input: 'hi') { |c| c.record(output: 'hello', input_tokens: 3, output_tokens: 5) }
    apply(parse('map' => { 'flows' => [] }, 'defaultPolicy' => { 'flow' => 'd', 'traces' => { 'sampleRate' => 1 }, 'logs' => {}, 'llm' => { 'capturePrompts' => true } }))
    Flowhawk.trace_llm(system: 'anthropic', model: 'claude-haiku-5-5', input: 'hi') { |c| c.record(output: 'hello', output_tokens: 5, finish_reason: 'end_turn') }
    assert_raises(ArgumentError) { Flowhawk.trace_llm(system: 'anthropic', model: 'm') { raise ArgumentError, 'boom' } }
    off, on, failed = exp.finished_spans
    assert_equal :client, off.kind
    assert_equal 'chat claude-haiku-5-5', off.name
    assert_equal 5, off.attributes['gen_ai.usage.output_tokens']
    refute off.attributes.key?('gen_ai.prompt')
    assert_equal 'hi', on.attributes['gen_ai.prompt']
    assert_equal 'hello', on.attributes['gen_ai.completion']
    assert_equal 'claude-haiku-5-5', on.attributes['gen_ai.response.model']
    assert_equal 'ArgumentError', failed.attributes['error.type']
    assert_equal OpenTelemetry::Trace::Status::ERROR, failed.status.code
  ensure
    OpenTelemetry.tracer_provider = prev
  end

  def metrics_provider
    mp = OpenTelemetry::SDK::Metrics::MeterProvider.new
    Flowhawk.add_step_view(mp)
    reader = OpenTelemetry::SDK::Metrics::Export::InMemoryMetricPullExporter.new(default_aggregation: Flowhawk::DELTA_AGGREGATION)
    reader.singleton_class.prepend(Flowhawk::AppMetrics::ReadGauges)
    mp.add_metric_reader(reader)
    [mp, reader]
  end

  def test_entry_spans_record_delta_step_histogram
    apply(config)
    mp, reader = metrics_provider
    ins = Flowhawk.make_instruments(mp.meter('flowhawk-sdk'))
    tp, = provider('web', ins)
    s = server(tp.tracer('t'), 'http.method', 'POST', 'http.target', '/checkout')
    s.status = OpenTelemetry::Trace::Status.error('x')
    s.finish
    reader.pull
    h = reader.metric_snapshots.find { |m| m.name == 'business.step.duration' }
    assert_equal 'ms', h.unit
    assert_equal :delta, h.aggregation_temporality
    pt = h.data_points.first
    assert_equal 1, pt.count
    assert_equal Flowhawk::STEP_BUCKETS, pt.explicit_bounds
    assert_equal({ 'business.flow' => 'checkout', 'business.step' => 'place-order', 'status' => 'error' }, pt.attributes)
    assert_equal :delta, reader.metric_snapshots.find { |m| m.name == 'business.step.requests' }.aggregation_temporality
  end

  def test_handoff_step_records_end_to_end_time
    apply(config)
    mp, reader = metrics_provider
    ins = Flowhawk.make_instruments(mp.meter('flowhawk-sdk'))
    tp, exp = provider('orders', ins)
    t = tp.tracer('t')
    elapsed = lambda do
      reader.pull
      pts = reader.metric_snapshots.select { |m| m.name == 'business.flow.elapsed' }.flat_map(&:data_points).select { |p| p.count.positive? }
      reader.reset
      pts
    end
    # The first step: an entry, but nothing to continue, so no end-to-end time.
    server(t, 'http.method', 'POST', 'http.target', '/checkout').finish
    assert_empty elapsed.call
    # The next step in this service, 2 s after the flow started upstream.
    start = ((Time.now.to_f * 1000).to_i - 2000).to_s
    server(t, 'http.request.method', 'POST', 'url.path', '/orders', parent: flow_baggage('checkout', 'place-order', start)).finish
    pts = elapsed.call
    assert_equal 1, pts.length
    assert pts[0].sum >= 2000 && pts[0].sum < 10_000, pts[0].sum.to_s
    assert_equal({ 'business.flow' => 'checkout', 'business.step' => 'create-order', 'status' => 'ok' }, pts[0].attributes)
    # Baggage from an older SDK without a start: the step still moves on, without an end-to-end time.
    server(t, 'http.request.method', 'POST', 'url.path', '/orders', parent: flow_baggage('checkout', 'place-order', nil)).finish
    assert_empty elapsed.call
    assert_equal %w[checkout create-order true], flow_of(exp.finished_spans[2])
  end

  # A local HTTP server; the block returns the /v1/opamp body, or nil for a 401. OTLP paths get an empty answer. Returns [url, seen, thread].
  def serve
    srv = TCPServer.new('127.0.0.1', 0)
    seen = []
    thread = Thread.new do
      loop do
        c = srv.accept
        line = c.gets
        headers = {}
        while (h = c.gets) && h != "\r\n"
          k, v = h.split(':', 2)
          headers[k.downcase] = v.strip
        end
        c.read(headers['content-length'].to_i)
        seen << "#{line.split[1]} #{headers['authorization']}"
        path = line.split[1]
        body = path == '/v1/opamp' ? yield(headers) : ''
        c.write(body.nil? ? "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" : "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
        c.close
      end
    rescue IOError
      nil
    end
    ["http://127.0.0.1:#{srv.addr[1]}", seen, thread, srv]
  end

  def test_control_client_sends_the_ingest_key_as_bearer_token
    cfg = { 'map' => MAP_JSON, 'policies' => {}, 'defaultPolicy' => BACKGROUND_POLICY }
    url, seen, _, srv = serve do |h|
      h['authorization'] == 'Bearer wrong' ? nil : JSON.generate('instance_uid' => 'x', 'poll_interval_s' => 60, 'remote_config' => { 'config_hash' => 'abc', 'config' => cfg })
    end
    c = Flowhawk::ControlClient.new(url, 'shop', nil, 'flowhawk_ingest_abc')
    assert_equal 60, c.poll
    assert_equal 'abc', Flowhawk::State.applied.config_hash
    assert_equal 'APPLIED', c.status['status']
    assert_equal 60, Flowhawk::ControlClient.new(url, 'shop').poll
    e = assert_raises(RuntimeError) { Flowhawk::ControlClient.new(url, 'shop', nil, 'wrong').poll }
    assert_includes e.message, 'ingest key was rejected'
    assert_equal ['/v1/opamp Bearer flowhawk_ingest_abc', '/v1/opamp ', '/v1/opamp Bearer wrong'], seen
  ensure
    srv&.close
  end

  def test_control_client_keeps_previous_config_on_invalid_one
    apply(config)
    url, _, _, srv = serve { |_| JSON.generate('remote_config' => { 'config_hash' => 'bad', 'config' => { 'map' => { 'flows' => [] } } }) }
    c = Flowhawk::ControlClient.new(url, 'shop')
    c.poll
    assert_equal 'h', Flowhawk::State.applied.config_hash
    assert_equal 'FAILED', c.status['status']
  ensure
    srv&.close
  end

  def test_ingest_key_may_go_to_https_or_this_machine
    ['https://api.flowhawk.dev', 'http://localhost:4000', 'http://127.0.0.1:4000', 'http://[::1]:4000', 'http://api.localhost'].each do |url|
      assert_nil Flowhawk::ControlClient.insecure_control_url(url, 'flowhawk_ingest_abc', false), url
    end
  end

  def test_telemetry_over_plain_http_to_another_machine_warns
    ['https://ingest.flowhawk.dev', 'http://localhost:4318', 'http://127.0.0.1:4318', 'http://[::1]:4318'].each do |url|
      assert_nil Flowhawk::ControlClient.plain_http_key_warning(url, 'flowhawk_ingest_abc', false), url
    end
    assert_nil Flowhawk::ControlClient.plain_http_key_warning('http://otel-collector:4318', 'flowhawk_ingest_abc', true)
    assert_nil Flowhawk::ControlClient.plain_http_key_warning('http://otel-collector:4318', nil, false)
    assert Flowhawk::ControlClient.plain_http_key_warning('http://otel-collector:4318', 'flowhawk_ingest_abc', false)
                                  .start_with?('sending the ingest key to http://otel-collector:4318 over plain http')
  end

  def test_ingest_key_never_goes_over_plain_http_to_another_machine
    assert_includes Flowhawk::ControlClient.insecure_control_url('http://api.flowhawk.dev', 'flowhawk_ingest_abc', false),
                    'refusing to send the ingest key to http://api.flowhawk.dev'
    assert_nil Flowhawk::ControlClient.insecure_control_url('http://api:4000', 'flowhawk_ingest_abc', true)
    assert_nil Flowhawk::ControlClient.insecure_control_url('http://api:4000', nil, false)
  end

  def metrics_config(custom)
    pol = { 'flow' => 'checkout', 'traces' => { 'sampleRate' => 0.25 }, 'logs' => {}, 'metrics' => { 'enabled' => true, 'custom' => custom } }
    parse('map' => { 'flows' => [] }, 'policies' => { 'checkout' => pol }, 'defaultPolicy' => pol.merge('flow' => 'default'),
          'metrics' => { 'runtime' => 'off', 'services' => { 'orders' => { 'runtime' => 'full' } }, 'keep' => { 'orders.placed' => ['plan'] }, 'drop' => ['queue.gone'] })
  end

  def test_app_metrics_carry_flow_and_keep_only_declared_labels
    c = metrics_config(true)
    fs = Flowhawk::FlowStep.new('checkout', 'place-order')
    pl = Flowhawk::AppMetrics.method(:point_labels)
    assert_equal({ 'plan' => 'team', 'business.flow' => 'checkout', 'business.step' => 'place-order' }, pl.call('orders.placed', { 'plan' => 'team', 'user_id' => 'u1' }, fs, c))
    assert_equal({ 'queue' => 'emails' }, pl.call('queue.depth', { queue: 'emails' }, nil, c))
    assert_equal({ 'business.flow' => 'payouts' }, pl.call('x', { 'business.flow' => 'payouts' }, fs, c))
    assert_nil pl.call('orders.placed', { 'plan' => 'team' }, fs, metrics_config(false))
    assert_nil pl.call('queue.gone', nil, nil, c)
  end

  def test_metric_helpers_record_with_the_request_flow
    apply(config)
    mp, reader = metrics_provider
    prev_mp = OpenTelemetry.meter_provider
    prev_tp = OpenTelemetry.tracer_provider
    OpenTelemetry.meter_provider = mp
    tp, = provider
    OpenTelemetry.tracer_provider = tp
    Flowhawk::AppMetrics.reset
    root = server(tp.tracer('t'), 'http.method', 'POST', 'http.target', '/checkout')
    OpenTelemetry::Trace.with_span(root) { Flowhawk.count('orders.placed', labels: { plan: 'team' }) }
    root.finish
    Flowhawk.gauge('queue.depth', labels: { queue: 'emails' }) { 7 }
    reader.pull
    count = reader.metric_snapshots.find { |m| m.name == 'orders.placed' }
    assert_equal :delta, count.aggregation_temporality
    assert_equal({ 'plan' => 'team', 'business.flow' => 'checkout', 'business.step' => 'place-order' }, count.data_points.first.attributes)
    g = reader.metric_snapshots.find { |m| m.name == 'queue.depth' }
    assert_equal 7, g.data_points.first.value
    assert_equal({ 'queue' => 'emails' }, g.data_points.first.attributes)
  ensure
    Flowhawk::AppMetrics.reset
    OpenTelemetry.meter_provider = prev_mp
    OpenTelemetry.tracer_provider = prev_tp
  end

  def test_runtime_level_defaults
    c = metrics_config(true)
    assert_equal 'full', Flowhawk::State.runtime_level('orders', c)
    assert_equal 'off', Flowhawk::State.runtime_level('web', c)
    assert_equal 'standard', Flowhawk::State.runtime_level('web', nil)
  end

  def test_database_spans_get_code_location
    tp, exp = provider('svc')
    tp.tracer('t').start_span('SELECT', kind: :client, attributes: { 'db.system' => 'postgresql' }).finish
    t = exp.finished_spans[0].attributes
    assert t['code.file.path'].end_with?('sdk_test.rb'), t['code.file.path']
    assert_includes t['code.stacktrace'], 'sdk_test.rb:'
    frames = [['data/db.rb', 42], ['orders/repo.rb', 12]]
    Flowhawk::CodeLocation.skip = ['data/db.rb']
    assert_equal frames[1], Flowhawk::CodeLocation.pick(frames)
    Flowhawk::CodeLocation.skip = ['data/', 'orders/']
    assert_equal frames[0], Flowhawk::CodeLocation.pick(frames)
  end

  def test_with_step_tags_an_entry_and_reraises
    apply(config)
    tp, exp = provider
    prev = OpenTelemetry.tracer_provider
    OpenTelemetry.tracer_provider = tp
    assert_raises(RuntimeError) do
      Flowhawk.with_step('payouts', 'run-batch') do
        assert_equal 'run-batch', Flowhawk.current_flow.step
        raise 'boom'
      end
    end
    assert_equal %w[payouts run-batch true], flow_of(exp.finished_spans[0])
    assert_equal OpenTelemetry::Trace::Status::ERROR, exp.finished_spans[0].status.code
  ensure
    OpenTelemetry.tracer_provider = prev
  end

  def test_sql_comment_tags
    Flowhawk::SqlComment.set(true, 'orders')
    tp, = provider('orders')
    span = tp.tracer('t').start_span('handler', attributes: { 'business.flow' => 'checkout', 'business.step' => 'pay it' })
    sid = span.context.hex_span_id
    at = lambda do |trace_id|
      sc = OpenTelemetry::Trace::SpanContext.new(trace_id: [trace_id].pack('H*'), span_id: span.context.span_id, trace_flags: OpenTelemetry::Trace::TraceFlags::SAMPLED)
      OpenTelemetry::Trace.context_with_span(OpenTelemetry::Trace.non_recording_span(sc), parent_context: OpenTelemetry::Context.empty)
    end
    # No config yet: every trace is kept, so every query carries its traceparent.
    assert_equal "/*flow='checkout',service='orders',step='pay%20it',traceparent='00-#{HIGH}-#{sid}-01'*/", Flowhawk::SqlComment.comment(at.call(HIGH))
    apply(config) # checkout keeps 25% of traces
    assert_equal "/*flow='checkout',service='orders',step='pay%20it'*/", Flowhawk::SqlComment.comment(at.call(HIGH))
    assert_includes Flowhawk::SqlComment.comment(at.call(LOW)), "traceparent='00-#{LOW}-"
    assert_equal "SELECT 1 /*flow='checkout',service='orders',step='pay%20it'*/;", Flowhawk::SqlComment.tag('SELECT 1;', at.call(HIGH))
    assert_equal "SELECT 1 /*flow='x'*/", Flowhawk::SqlComment.tag("SELECT 1 /*flow='x'*/", at.call(HIGH))
    assert_equal 'SELECT 1', Flowhawk::SqlComment.tag('SELECT 1', OpenTelemetry::Context.empty) # outside a flow
    assert_equal "a%20b\\'c%C3%A9", Flowhawk::SqlComment.enc("a b'c\u00e9")
    Flowhawk::SqlComment.set(false, 'orders')
    assert_equal 'SELECT 1', Flowhawk::SqlComment.tag('SELECT 1', at.call(HIGH))
  ensure
    span&.finish
    Flowhawk::SqlComment.set(true, '')
  end

  module ::PG
    # Stands in for the pg gem's connection: returns the SQL it was sent.
    class Connection
      def exec(sql, *) = sql
      def exec_params(sql, params) = [sql, params]
      def exec_prepared(name, params) = [name, params]
    end
  end

  def test_pg_queries_are_tagged
    Flowhawk::SqlComment.set(true, 'orders')
    Flowhawk::SqlComment.instrument
    Flowhawk::SqlComment.instrument # once only
    apply(config)
    tp, = provider('orders')
    root = server(tp.tracer('t'), 'http.method', 'POST', 'http.target', '/checkout')
    conn = ::PG::Connection.new
    OpenTelemetry::Trace.with_span(root) do
      assert_equal "SELECT 1 /*flow='checkout',service='orders',step='place-order'*/", conn.exec('SELECT 1').sub(/,traceparent='[^']*'/, '')
      assert_match(%r{\ASELECT \$1 /\*flow='checkout'}, conn.exec_params('SELECT $1', [1])[0])
      assert_equal ['stmt', [1]], conn.exec_prepared('stmt', [1]) # prepared statements keep their text
    end
    root.finish
    assert_equal 'SELECT 1', conn.exec('SELECT 1') # outside a flow
    assert_equal 1, ::PG::Connection.ancestors.count(Flowhawk::SqlComment::PgTags)
  ensure
    Flowhawk::SqlComment.set(true, '')
  end

  def test_installs_rack_net_http_and_logger_instrumentation
    Flowhawk.send(:install_instrumentation)
    [OpenTelemetry::Instrumentation::Rack, OpenTelemetry::Instrumentation::Net::HTTP, OpenTelemetry::Instrumentation::Logger].each do |m|
      assert m::Instrumentation.instance.installed?, m.name
    end
    assert OpenTelemetry.logger.send(:skip_otel_emit?) # the SDK's own errors never become exported logs
    assert_equal ::Rack::Events, Flowhawk.middleware.first
  end

  def test_init_exports_with_the_ingest_key
    url, seen, _, srv = serve { |_| '{"poll_interval_s": 60}' }
    Flowhawk.init(service: 'shop', endpoint: url, control_url: url, api_key: 'flowhawk_ingest_abc', instrument: false)
    OpenTelemetry.tracer_provider.tracer('t').in_span('work') do
      Flowhawk.count('orders.placed', labels: { plan: 'team' })
      Flowhawk.logger.warn('hello')
    end
    sleep 0.3 # the first control poll
    Flowhawk.shutdown
    %w[/v1/traces /v1/metrics /v1/logs /v1/opamp].each { |p| assert_includes seen, "#{p} Bearer flowhawk_ingest_abc" }
  ensure
    srv&.close
  end

  def test_sentry_trace_continues_the_trace_and_traceparent_wins
    vectors = JSON.parse(File.read(File.expand_path('../../schema/sentry-trace-vectors.json', __dir__)))['vectors']
    vectors.each do |v|
      got = Flowhawk::SentryTracePropagator.parse(v['header'])
      if v['traceId']
        assert_equal [v['traceId'], v['spanId']], got, v['header']
      else
        assert_nil got, v['header']
      end
    end
    p = OpenTelemetry::Context::Propagation::CompositeTextMapPropagator.compose_propagators(
      [Flowhawk::SentryTracePropagator.new, OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator, Flowhawk::BusinessBaggagePropagator.new]
    )
    root = OpenTelemetry::Context.empty
    sc = OpenTelemetry::Trace.current_span(p.extract({ 'sentry-trace' => vectors[1]['header'], 'baggage' => 'sentry-trace_id=x' }, context: root)).context
    assert_equal vectors[1]['traceId'], sc.hex_trace_id
    assert_equal vectors[1]['spanId'], sc.hex_span_id
    assert sc.trace_flags.sampled? # the app sent -0: our sampling decides
    assert sc.remote?
    both = OpenTelemetry::Trace.current_span(p.extract(
      { 'sentry-trace' => vectors[0]['header'], 'traceparent' => '00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01' }, context: root
    )).context
    assert_equal '0af7651916cd43dd8448eb211c80319c', both.hex_trace_id
    refute OpenTelemetry::Trace.current_span(p.extract({ 'sentry-trace' => 'nope' }, context: root)).context.valid?
  end

  def test_match_vectors_shared_with_every_sdk
    v = JSON.parse(File.read(File.expand_path('../../schema/match-vectors.json', __dir__)))
    v['match'].each do |c|
      f = c['facts']
      facts = Flowhawk::SpanFacts.new(service: f['service'], method: f['method'], path: f['path'], span_name: f['spanName'], queue: f['queue'], attributes: f['attributes'])
      got = Flowhawk::Match.match_step(v['map'], facts, c['inner'])
      if c['expect'].nil?
        assert_nil got, c['name']
      else
        assert_equal c['expect'], { 'flow' => got&.flow, 'step' => got&.step }, c['name']
      end
    end
    v['entry'].each { |c| assert_equal c['expect'], Flowhawk::Match.entry_match(c['kind'], c['hasParent']), c.inspect }
    v['glob'].each { |c| assert_equal c['expect'], Flowhawk::Match.glob_match?(c['pattern'], c['value']), c.inspect }
    refute_empty v['handoff']
    v['handoff'].each do |c|
      f = c['facts']
      facts = Flowhawk::SpanFacts.new(service: f['service'], method: f['method'], path: f['path'], span_name: f['spanName'], queue: f['queue'], attributes: f['attributes'])
      got = Flowhawk::Match.handoff_step(v['map'], Flowhawk::FlowStep.new(c['inherited']['flow'], c['inherited']['step']), c['kind'], facts)
      if c['expect'].nil?
        assert_nil got, c['name']
      else
        assert_equal c['expect'], { 'flow' => got&.flow, 'step' => got&.step }, c['name']
      end
    end
    v['flowStart'].each do |c|
      got = Flowhawk::Match.parse_flow_start(c['value'], c['now'])
      c['expect'].nil? ? assert_nil(got, c.inspect) : assert_equal(c['expect'], got, c.inspect)
    end
    # Through the config parser, as the map arrives from the control plane: it keeps where matches and failWhen rules.
    m = parse('map' => v['map'], 'policies' => {}, 'defaultPolicy' => BACKGROUND_POLICY)['map']
    v['failed'].each do |c|
      assert_equal c['expect'], Flowhawk::Match.step_failed?(m, Flowhawk::FlowStep.new(c['flow'], c['step']), c['attributes'], c['error']), c['name']
    end
    refute_nil Flowhawk::Match.match_step(m, Flowhawk::SpanFacts.new(service: 'api', attributes: { 'graphql.operation.name' => 'createOrder' }))
  end

  # A request whose caller didn't sample it (traceparent ...-00) still records: the step metric counts it and the tail
  # sampler decides whether it is kept.
  def test_a_request_whose_caller_did_not_sample_it_still_counts
    cfg = parse('map' => MAP_JSON, 'policies' => {}, 'defaultPolicy' => BACKGROUND_POLICY.merge('traces' => BACKGROUND_POLICY['traces'].merge('sampleRate' => 1)))
    apply(cfg)
    recorded = []
    hist = Object.new
    hist.define_singleton_method(:record) { |_v, attributes:| recorded << "#{attributes['business.flow']}/#{attributes['business.step']}" }
    count = Object.new
    count.define_singleton_method(:add) { |_n, attributes:| nil }
    ins = Flowhawk::StepInstruments.new(hist, count)
    nxt = Collect.new
    tp = OpenTelemetry::SDK::Trace::TracerProvider.new(sampler: Flowhawk::FlowTagger::SAMPLER)
    tp.add_span_processor(Flowhawk::FlowTagger.new('web', -> { ins }))
    tp.add_span_processor(Flowhawk::TailSampler.new(nxt, config: -> { cfg }, sweep: false))
    carrier = { 'traceparent' => '00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-00' }
    unsampled = OpenTelemetry::Trace::Propagation::TraceContext::TextMapPropagator.new.extract(carrier, context: OpenTelemetry::Context.empty)
    s = server(tp.tracer('t'), 'http.method', 'POST', 'http.target', '/checkout', parent: unsampled)
    assert s.recording?
    s.finish
    assert_equal ['checkout/place-order'], recorded
    assert_equal 1, nxt.out.size
    assert_equal '0af7651916cd43dd8448eb211c80319c', nxt.out[0].to_span_data.hex_trace_id
  end

  # A step's failWhen rules fail a run with no error status: the step metric, the tail decision and the exported span agree.
  def test_fail_when_fails_a_run_without_an_error_status
    fail_map = { 'flows' => [{ 'id' => 'shop', 'name' => 'Shop', 'criticality' => 'critical', 'steps' => [
      { 'id' => 'pay', 'name' => 'Pay', 'match' => [{ 'route' => 'POST /pay' }], 'failWhen' => [{ 'http.response.status_code' => '4*' }] }
    ] }] }
    cfg = parse('map' => fail_map, 'policies' => {}, 'defaultPolicy' => BACKGROUND_POLICY)
    apply(cfg)
    recorded = []
    hist = Object.new
    hist.define_singleton_method(:record) { |_v, attributes:| recorded << attributes['status'] }
    count = Object.new
    count.define_singleton_method(:add) { |_n, attributes:| nil }
    ins = Flowhawk::StepInstruments.new(hist, count)
    nxt = Collect.new
    tp = OpenTelemetry::SDK::Trace::TracerProvider.new
    tp.add_span_processor(Flowhawk::FlowTagger.new('api', -> { ins }))
    tp.add_span_processor(Flowhawk::TailSampler.new(nxt, config: -> { cfg }, sweep: false))
    t = tp.tracer('t')
    [402, 200].each do |code|
      s = server(t, 'http.request.method', 'POST', 'url.path', '/pay')
      s.set_attribute('http.response.status_code', code)
      s.finish
    end
    assert_equal %w[error ok], recorded
    assert_equal 1, nxt.out.size
    assert_equal OpenTelemetry::Trace::Status::ERROR, nxt.out[0].to_span_data.status.code
    assert_equal 'error', tags(nxt.out[0])['flowhawk.keep_reason']
  end
end
