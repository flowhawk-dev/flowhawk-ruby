# frozen_string_literal: true

require 'time'

# The remote config currently applied in this process. Replaced atomically (one reference swap) by the control
# client; everything else reads it through these helpers.
module Flowhawk
  Applied = Struct.new(:config_hash, :config)

  module State
    # Attributes redacted by default (DEFAULT_REDACT_ATTRIBUTES in packages/schema/src/index.ts). Applied when no
    # policy is loaded (before the first config, or after the control plane has been unreachable), so redaction
    # fails closed.
    DEFAULT_REDACT_ATTRIBUTES = ['user.email', 'card.number', 'http.request.header.authorization', 'http.request.header.cookie', 'http.response.header.set-cookie', 'http.request.header.x-api-key'].freeze
    UNSET = Object.new.freeze

    @applied = nil
    @kept = 0
    @dropped = 0

    class << self
      # Counters reported in the control-plane health message.
      attr_accessor :applied, :kept, :dropped

      def config(cfg = UNSET)
        cfg.equal?(UNSET) ? @applied&.config : cfg
      end

      # [drop, redact] for a policy; with no policy, nothing dropped and the default redaction.
      def attribute_rules(policy)
        return [[], DEFAULT_REDACT_ATTRIBUTES] unless policy

        [policy['attributes']['drop'], policy['attributes']['redact']]
      end

      # Policy for a flow, or the default policy for unmatched spans. nil until a config arrives.
      def policy_for(flow, cfg = UNSET)
        c = config(cfg)
        return nil unless c

        (flow && c['policies'][flow]) || c['defaultPolicy']
      end

      # Effective trace sample rate: the policy's rate or an active boost, whichever is higher.
      def rate_for(flow, cfg = UNSET, now_ms = nil)
        c = config(cfg)
        p = policy_for(flow, c)
        return 1 unless p && c # no config yet: keep everything

        now = now_ms || (Time.now.to_f * 1000)
        boost = flow ? c['boosts'][flow] : nil
        boosted = boost.is_a?(Hash) && parse_ms(boost['until']) > now ? (boost['rate'] || 0) : 0
        [1, [p['traces']['sampleRate'], boosted].max].min
      end

      # The runtime metrics level for a service. Standard until a config arrives.
      def runtime_level(service, cfg = UNSET)
        m = (config(cfg) || {})['metrics'] || {}
        (m.dig('services', service) || {})['runtime'] || m['runtime'] || 'standard'
      end

      private

      # Date.parse: NaN for anything unparseable, which never compares greater.
      def parse_ms(iso)
        Time.iso8601(iso.to_s).to_f * 1000
      rescue ArgumentError
        Float::NAN
      end
    end
  end
end
