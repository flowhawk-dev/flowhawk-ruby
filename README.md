# Flowhawk SDK for Ruby

The OpenTelemetry Ruby SDK plus business-flow tagging, policy-driven tail sampling, redaction, LLM spans and remote control. It behaves like the Node, Python, Go, Java and .NET SDKs; see [docs/spec/technical/sdks.md](../../docs/spec/technical/sdks.md).

Ruby 3.1 or later. Not on RubyGems yet: `gem 'flowhawk-sdk', path: 'packages/sdk-ruby'` in your Gemfile.

## Where it sends

On the hosted service, set these where the service runs. The key is a **Services** key from Settings > API keys.

```
FLOWHAWK_API_KEY=<ingest key>
FLOWHAWK_CONTROL_URL=https://api.flowhawk.dev
OTEL_EXPORTER_OTLP_ENDPOINT=https://ingest.flowhawk.dev
FLOWHAWK_ENVIRONMENT=production
```

Without the two addresses the SDK sends to a Flowhawk on this machine (`http://localhost:4000` and `http://localhost:4318`). Set `FLOWHAWK_ENVIRONMENT` (or `RAILS_ENV` / `RACK_ENV`) where the service runs in production: flow health, flow alerts and the watcher count `production` and `prod` only, and an SDK with no environment reports `development`.

## Start it

Rails, in `config/initializers/flowhawk.rb`:

```ruby
require 'flowhawk'
Flowhawk.init(service: 'orders') # api_key defaults to FLOWHAWK_API_KEY
```

Add `opentelemetry-instrumentation-all` (or `-rails`, `-pg`, `-sidekiq` and so on) to the Gemfile and `init` installs every instrumentation it finds. Rack, Net::HTTP and Ruby's `Logger` come with this gem.

Plain Rack and Sinatra apps, in `config.ru`:

```ruby
require 'flowhawk'
Flowhawk.init(service: 'orders')
use(*Flowhawk.middleware)
run App
```

Incoming requests are matched to business steps, and outgoing Net::HTTP calls carry the flow to the next service in baggage. `Logger` records (including `Rails.logger`) are exported with the request's trace, flow and step. Queries sent through the `pg` and `mysql2` gems (so ActiveRecord too) get SQL comment tags (`/*flow='checkout',service='orders',step='pay'*/`, plus the traceparent on sampled traces), so database load splits by flow; `Flowhawk.tag_sql(sql)` tags a query for any other driver.

## Helpers

```ruby
Flowhawk.count('orders.placed', labels: { plan: 'team' }) # carries the request's flow and step
Flowhawk.histogram('basket.size', items.size)
Flowhawk.gauge('queue.depth', labels: { queue: 'emails' }) { queue.size }

Flowhawk.with_step('payouts', 'run-batch') { run_batch } # jobs no route matches

Flowhawk.set_customer(account.id) # who the request is for (an id, not an email): their page lists it
Flowhawk.record_error(e)          # an exception you rescued: an issue, and the request counts as failed

Flowhawk.trace_llm(system: 'anthropic', model: 'claude-haiku-5-5', input: prompt) do |call|
  reply = client.messages.create(**params)
  call.record(output: reply.content.first.text, input_tokens: reply.usage.input_tokens, output_tokens: reply.usage.output_tokens)
  reply
end

Flowhawk.logger.info('order placed', 'order.id' => id)
```

`Flowhawk.current_flow` is the request's flow and step; `Flowhawk.current_config` is the applied remote config.

## Options

`Flowhawk.init` keywords, each with an environment default: `service` (`OTEL_SERVICE_NAME`), `version` (`FLOWHAWK_SERVICE_VERSION`), `environment` (`FLOWHAWK_ENVIRONMENT`, then `RAILS_ENV` and `RACK_ENV`), `endpoint` (`OTEL_EXPORTER_OTLP_ENDPOINT`, default `http://localhost:4318`), `control_url` (`FLOWHAWK_CONTROL_URL`, default `http://localhost:4000`), `api_key` (`FLOWHAWK_API_KEY`), `code_skip` (`FLOWHAWK_CODE_SKIP`, comma separated), `sql_comments` (`FLOWHAWK_SQL_COMMENTS=off` turns them off) and `instrument: false` to skip installing instrumentations. The ingest key is only sent over https, or over plain http to this machine; `FLOWHAWK_ALLOW_INSECURE_CONTROL_URL=true` allows a private network.

Tests: `bundle install && bundle exec rake test`.
