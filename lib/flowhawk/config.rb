# frozen_string_literal: true

# Validation of the remote config (SdkRemoteConfig in packages/schema/src/api.ts) with the same rules and
# defaults as the zod schemas BusinessMap and CollectionPolicy in config.ts. Configs stay plain hashes with
# the JSON (camelCase) string keys.
module Flowhawk
  class ConfigError < StandardError; end

  module Config
    ID = /\A[a-z0-9][a-z0-9-]*\z/
    CRITICALITY = %w[critical important background].freeze
    LEVELS = %w[debug info warn error].freeze
    METRIC_LEVELS = %w[off standard full].freeze

    module_function

    def obj(v, where)
      raise ConfigError, "#{where}: expected object" unless v.is_a?(Hash)

      v
    end

    def str(v, where)
      raise ConfigError, "#{where}: expected string" unless v.is_a?(String)

      v
    end

    def opt_str(o, k, where)
      o[k].nil? ? nil : str(o[k], "#{where}.#{k}")
    end

    def bool(o, k, where, default)
      v = o[k]
      return default if v.nil?
      raise ConfigError, "#{where}.#{k}: expected boolean" unless [true, false].include?(v)

      v
    end

    def num(v, where)
      raise ConfigError, "#{where}: expected number" unless v.is_a?(Numeric) && v.to_f.finite?

      v
    end

    def id(v, where)
      s = str(v, where)
      raise ConfigError, "#{where}: ids are lowercase letters, digits and dashes" unless ID.match?(s)

      s
    end

    def str_list(o, k, where)
      v = o[k]
      return [] if v.nil?
      raise ConfigError, "#{where}.#{k}: expected array" unless v.is_a?(Array)

      v.each_with_index.map { |x, i| str(x, "#{where}.#{k}[#{i}]") }
    end

    def parse_policy(raw, where = 'policy')
      p = obj(raw, where)
      t = obj(p['traces'], "#{where}.traces")
      rate = num(t['sampleRate'], "#{where}.traces.sampleRate")
      raise ConfigError, "#{where}.traces.sampleRate: must be in 0..1" unless rate.between?(0, 1)

      traces = {
        'enabled' => bool(t, 'enabled', "#{where}.traces", true),
        'sampleRate' => rate,
        'keepErrors' => bool(t, 'keepErrors', "#{where}.traces", true)
      }
      unless t['keepSlowerThanMs'].nil?
        slow = num(t['keepSlowerThanMs'], "#{where}.traces.keepSlowerThanMs")
        raise ConfigError, "#{where}.traces.keepSlowerThanMs: must be positive" unless slow.positive?

        traces['keepSlowerThanMs'] = slow
      end
      lg = obj(p['logs'], "#{where}.logs")
      level = lg.fetch('level', 'info')
      raise ConfigError, "#{where}.logs.level: expected one of #{LEVELS.join(', ')}" unless LEVELS.include?(level)

      m = obj(p.fetch('metrics', { 'enabled' => true }), "#{where}.metrics")
      a = obj(p.fetch('attributes', {}), "#{where}.attributes")
      llm = obj(p.fetch('llm', {}), "#{where}.llm")
      r = obj(p.fetch('replay', {}), "#{where}.replay")
      replay_rate = num(r.fetch('sampleRate', 0.25), "#{where}.replay.sampleRate")
      raise ConfigError, "#{where}.replay.sampleRate: must be in 0..1" unless replay_rate.between?(0, 1)

      {
        'flow' => id(p['flow'], "#{where}.flow"),
        'traces' => traces,
        'logs' => { 'enabled' => bool(lg, 'enabled', "#{where}.logs", true), 'level' => level },
        'metrics' => { 'enabled' => bool(m, 'enabled', "#{where}.metrics", true), 'custom' => bool(m, 'custom', "#{where}.metrics", true) },
        'attributes' => { 'drop' => str_list(a, 'drop', "#{where}.attributes"), 'redact' => str_list(a, 'redact', "#{where}.attributes") },
        'llm' => { 'capturePrompts' => bool(llm, 'capturePrompts', "#{where}.llm", false) },
        'replay' => {
          'enabled' => bool(r, 'enabled', "#{where}.replay", true),
          'maskInputs' => bool(r, 'maskInputs', "#{where}.replay", true),
          'maskText' => bool(r, 'maskText', "#{where}.replay", true),
          'sampleRate' => replay_rate
        }
      }
    end

    def parse_match(raw, where)
      o = obj(raw, where)
      m = %w[service route spanName queue].each_with_object({}) do |k, h|
        v = opt_str(o, k, where)
        h[k] = v unless v.nil?
      end
      m['where'] = str_map(o['where'], "#{where}.where") unless o['where'].nil?
      unless [m['route'], m['spanName'], m['queue']].any? { |v| v && !v.empty? } || (m['where'] && !m['where'].empty?)
        raise ConfigError, "#{where}: a match needs a route, spanName, queue or where"
      end

      m
    end

    def str_map(raw, where)
      obj(raw, where).to_h { |k, v| [k, str(v, "#{where}.#{k}")] }
    end

    def parse_step(raw, where)
      o = obj(raw, where)
      match = o['match']
      raise ConfigError, "#{where}.match: expected a non-empty array" unless match.is_a?(Array) && !match.empty?

      step = {
        'id' => id(o['id'], "#{where}.id"),
        'name' => str(o['name'], "#{where}.name"),
        'match' => match.each_with_index.map { |x, i| parse_match(x, "#{where}.match[#{i}]") }
      }
      fail = o['failWhen']
      unless fail.nil?
        raise ConfigError, "#{where}.failWhen: expected array" unless fail.is_a?(Array)

        step['failWhen'] = fail.each_with_index.map { |r, i| str_map(r, "#{where}.failWhen[#{i}]") }
      end
      step
    end

    def parse_flow(raw, where)
      o = obj(raw, where)
      crit = o['criticality']
      raise ConfigError, "#{where}.criticality: expected one of #{CRITICALITY.join(', ')}" unless CRITICALITY.include?(crit)

      steps = o['steps']
      raise ConfigError, "#{where}.steps: expected a non-empty array" unless steps.is_a?(Array) && !steps.empty?

      flow = { 'id' => id(o['id'], "#{where}.id"), 'name' => str(o['name'], "#{where}.name") }
      d = opt_str(o, 'description', where)
      flow['description'] = d unless d.nil?
      flow['criticality'] = crit
      unless o['slo'].nil?
        s = obj(o['slo'], "#{where}.slo")
        slo = {}
        unless s['availability'].nil?
          av = num(s['availability'], "#{where}.slo.availability")
          raise ConfigError, "#{where}.slo.availability: must be in 50..100" unless av.between?(50, 100)

          slo['availability'] = av
        end
        unless s['latencyP95Ms'].nil?
          lat = num(s['latencyP95Ms'], "#{where}.slo.latencyP95Ms")
          raise ConfigError, "#{where}.slo.latencyP95Ms: must be positive" unless lat.positive?

          slo['latencyP95Ms'] = lat
        end
        flow['slo'] = slo
      end
      flow['steps'] = steps.each_with_index.map { |x, i| parse_step(x, "#{where}.steps[#{i}]") }
      flow
    end

    def parse_map(raw)
      o = obj(raw, 'map')
      flows = o['flows']
      raise ConfigError, 'map.flows: expected array' unless flows.is_a?(Array)

      parsed = flows.each_with_index.map { |f, i| parse_flow(f, "map.flows[#{i}]") }
      seen = {}
      parsed.each do |f|
        raise ConfigError, "duplicate flow id #{f['id']}" if seen[f['id']]

        seen[f['id']] = true
        steps = {}
        f['steps'].each do |s|
          raise ConfigError, "duplicate step #{f['id']}.#{s['id']}" if steps[s['id']]

          steps[s['id']] = true
        end
      end
      { 'flows' => parsed }
    end

    def level(o, k, where)
      v = o[k]
      return nil if v.nil?
      raise ConfigError, "#{where}.#{k}: expected one of #{METRIC_LEVELS.join(', ')}" unless METRIC_LEVELS.include?(v)

      v
    end

    # The metrics block (optional: older servers send none): runtime level, per-service overrides, label allowlists.
    def parse_metrics(raw)
      return { 'runtime' => 'standard', 'services' => {}, 'keep' => {}, 'drop' => [] } if raw.nil?

      o = obj(raw, 'metrics')
      services = obj(o['services'] || {}, 'metrics.services').to_h do |name, s|
        lv = level(obj(s, "metrics.services.#{name}"), 'runtime', "metrics.services.#{name}")
        [name, lv ? { 'runtime' => lv } : {}]
      end
      keep = obj(o['keep'] || {}, 'metrics.keep').to_h { |name, v| [name, str_list({ 'k' => v }, 'k', "metrics.keep.#{name}")] }
      { 'runtime' => level(o, 'runtime', 'metrics') || 'standard', 'services' => services, 'keep' => keep, 'drop' => str_list(o, 'drop', 'metrics') }
    end

    # Validates a received config and fills schema defaults; raises ConfigError on an invalid one.
    def parse_remote_config(raw)
      o = obj(raw, 'config')
      policies = obj(o['policies'] || {}, 'policies').to_h { |flow, p| [flow, parse_policy(p, "policies.#{flow}")] }
      {
        'map' => parse_map(o['map']),
        'policies' => policies,
        'defaultPolicy' => parse_policy(o['defaultPolicy'], 'defaultPolicy'),
        'boosts' => o['boosts'] || {},
        'metrics' => parse_metrics(o['metrics'])
      }
    end
  end
end
