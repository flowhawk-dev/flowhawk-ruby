# frozen_string_literal: true

Gem::Specification.new do |s|
  s.name = 'flowhawk-sdk'
  s.version = '0.1.0'
  s.summary = 'OpenTelemetry Ruby SDK distribution with business-flow tagging and remote-controlled collection'
  s.authors = ['Flowhawk']
  s.email = 'hello@flowhawk.dev'
  s.license = 'Apache-2.0'
  s.homepage = 'https://flowhawk.dev/docs/sending-data'
  s.files = Dir['lib/**/*.rb', 'README.md', 'LICENSE'] # LICENSE is copied in from packages/LICENSE-SDK for a release
  s.require_paths = ['lib']
  s.required_ruby_version = '>= 3.1'

  s.add_dependency 'opentelemetry-exporter-otlp', '~> 0.37'
  s.add_dependency 'opentelemetry-exporter-otlp-logs', '~> 0.7'
  s.add_dependency 'opentelemetry-exporter-otlp-metrics', '~> 0.15'
  s.add_dependency 'opentelemetry-instrumentation-logger', '~> 0.5'
  s.add_dependency 'opentelemetry-instrumentation-net_http', '~> 0.29'
  s.add_dependency 'opentelemetry-instrumentation-rack', '~> 0.31'
  s.add_dependency 'opentelemetry-logs-sdk', '~> 0.8'
  s.add_dependency 'opentelemetry-metrics-sdk', '~> 0.22'
  s.add_dependency 'opentelemetry-sdk', '~> 1.13'
  s.metadata['rubygems_mfa_required'] = 'true'
end
