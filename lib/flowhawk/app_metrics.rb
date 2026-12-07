# frozen_string_literal: true

# App metrics with flow context: count, histogram, up_down and gauge over the OpenTelemetry Meter API; the Ruby
# twin of metrics.ts in @flowhawk/sdk-node. Recorded inside a request, a point gets business.flow and
# business.step from the active span. The catalog's label allowlist (metrics/*.yaml) is applied before recording,
# so labels nobody declared never create series.
module Flowhawk
  module AppMetrics
    METER = 'flowhawk-app'
    @instruments = {}
    @lock = Mutex.new

    class << self
      # The labels a point is recorded with, or nil when the metric is turned off in the catalog or the flow's
      # policy has custom metrics off.
      def point_labels(name, labels, flow, cfg = State::UNSET)
        c = State.config(cfg)
        metrics = (c || {})['metrics'] || {}
        return nil if (metrics['drop'] || []).include?(name)

        labels = (labels || {}).transform_keys(&:to_s)
        fs = labels[FLOW].nil? ? flow : FlowStep.new(labels[FLOW].to_s, labels.fetch(STEP, '').to_s)
        if fs
          p = State.policy_for(fs.flow, c)
          return nil if p && p.dig('metrics', 'custom') == false
        end
        keep = (metrics['keep'] || {})[name]
        out = labels.reject { |k, _| k == FLOW || k == STEP || (keep && !keep.include?(k)) }
        if fs
          out[FLOW] = fs.flow
          out[STEP] = fs.step unless fs.step.to_s.empty?
        end
        out
      end

      def instrument(kind, name, unit, description)
        @lock.synchronize do
          @instruments[[kind, name]] ||= begin
            meter = OpenTelemetry.meter_provider.meter(METER)
            case kind
            when :counter then meter.create_counter(name, unit: unit, description: description)
            when :histogram then meter.create_histogram(name, unit: unit, description: description)
            when :gauge then meter.create_gauge(name, unit: unit, description: description)
            else meter.create_up_down_counter(name, unit: unit, description: description)
            end
          end
        end
      end

      # Registers a gauge read on each export. The block returns a number, or [value, labels] pairs.
      def gauge(name, labels, unit, description, read)
        g = instrument(:gauge, name, unit, description)
        @lock.synchronize { (@gauges ||= []) << [name, labels, g, read] }
        g
      end

      # Reads every gauge into its instrument; runs just before each collection (ReadGauges). Read outside any
      # request, so a gauge reaches flows through the service unless its labels name a flow.
      def read_gauges
        (@lock.synchronize { (@gauges || []).dup }).each do |name, labels, g, read|
          r = begin
            read.call
          rescue StandardError
            next
          end
          points = r.is_a?(Numeric) ? [[r, labels || {}]] : Array(r).map { |v, pl| [v, (labels || {}).merge(pl || {})] }
          points.each do |v, pl|
            attrs = point_labels(name, pl, nil)
            g.record(v, attributes: attrs) if attrs && v.is_a?(Numeric)
          end
        end
      end

      # Instruments are cached per meter provider; a new provider (tests, re-init) starts over.
      def reset
        @lock.synchronize do
          @instruments.clear
          @gauges = []
        end
      end
    end

    # Prepended to a metric reader: gauges are read just before each collection.
    module ReadGauges
      def collect
        AppMetrics.read_gauges
        super
      end
    end
  end
end
