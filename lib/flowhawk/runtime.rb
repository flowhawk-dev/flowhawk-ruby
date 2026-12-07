# frozen_string_literal: true

require 'etc'

# Process metrics, the Ruby twin of runtime.ts in @flowhawk/sdk-node: the "standard" set is CPU and memory;
# "full" adds garbage collections, threads and heap. The level comes from workspace.yaml (metrics.runtime, with
# per-service overrides) through the remote config and is read on every export.
module Flowhawk
  module RuntimeMetrics
    METER = 'flowhawk-runtime'

    module_function

    def rss_bytes
      File.read('/proc/self/statm').split[1].to_f * Etc.sysconf(Etc::SC_PAGESIZE)
    rescue StandardError
      `ps -o rss= -p #{Process.pid}`.to_f * 1024
    end

    def start(service)
      meter = OpenTelemetry.meter_provider.meter(METER)
      cores = Etc.nprocessors
      last = { cpu: Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID), at: Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      on = lambda do |name, *levels|
        levels.include?(State.runtime_level(service)) && !(((State.config || {})['metrics'] || {})['drop'] || []).include?(name)
      end
      meter.create_observable_gauge('process.cpu.utilization', unit: '1',
                                                                description: 'CPU time used by the process per second of wall time, divided by the available cores',
                                                                callback: lambda {
                                                                  cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
                                                                  now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
                                                                  used = cpu - last[:cpu]
                                                                  wall = now - last[:at]
                                                                  last[:cpu] = cpu
                                                                  last[:at] = now
                                                                  wall.positive? && on.call('process.cpu.utilization', 'standard', 'full') ? used / wall / cores : nil
                                                                })
      meter.create_observable_gauge('process.memory.usage', unit: 'By', description: 'Resident set size',
                                                            callback: -> { on.call('process.memory.usage', 'standard', 'full') ? rss_bytes : nil })
      meter.create_observable_gauge('ruby.gc.count', description: 'Garbage collections since the process started',
                                                       callback: -> { on.call('ruby.gc.count', 'full') ? GC.count : nil })
      meter.create_observable_gauge('ruby.threads', description: 'Live threads',
                                                    callback: -> { on.call('ruby.threads', 'full') ? Thread.list.size : nil })
      meter.create_observable_gauge('ruby.heap.live_slots', description: 'Live object slots in the heap',
                                                            callback: -> { on.call('ruby.heap.live_slots', 'full') ? GC.stat(:heap_live_slots) : nil })
    end
  end
end
