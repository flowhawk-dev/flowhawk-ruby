# frozen_string_literal: true

require 'json'
require 'net/http'
require 'securerandom'
require 'uri'

# Remote-control client: polls the control plane's OpAMP endpoint (JSON over HTTP) and applies the returned
# config. Never raises into the host app; until a config arrives the SDK keeps everything and tags nothing, but
# still applies the default redaction.
module Flowhawk
  class ControlClient
    SDK_ID = "flowhawk-ruby/#{VERSION}"

    # The ingest key as the bearer token, for /v1/opamp and the OTLP exports; nothing without a key (local dev mode).
    def self.auth_headers(api_key)
      api_key && !api_key.empty? ? { 'Authorization' => "Bearer #{api_key}" } : {}
    end

    # Why the ingest key must not go to this control URL, or nil when it may: plain http sends it in the clear, so
    # it is allowed only to this machine (localhost, 127.x, ::1) or with FLOWHAWK_ALLOW_INSECURE_CONTROL_URL=true
    # (a private network). Without a key nothing secret is sent.
    def self.insecure_control_url(url, api_key, allow = ENV['FLOWHAWK_ALLOW_INSECURE_CONTROL_URL'] == 'true')
      return nil if api_key.nil? || api_key.empty? || allow

      u = URI.parse(url)
      return nil if u.scheme == 'https'

      host = u.host.to_s.delete('[]')
      return nil if u.scheme == 'http' && (host == 'localhost' || host.end_with?('.localhost') || host == '::1' || host.start_with?('127.'))

      origin = u.scheme ? "#{u.scheme}://#{u.host}#{":#{u.port}" if u.port && u.port != u.default_port}" : url
      "refusing to send the ingest key to #{origin} over plain http: use https, or set FLOWHAWK_ALLOW_INSECURE_CONTROL_URL=true on a private network"
    rescue URI::InvalidURIError
      "control URL #{url} is not a URL"
    end

    # A warning when telemetry carries the ingest key over plain http to another machine, or nil. Unlike the control
    # URL this is not refused: a collector on the team's own network often listens on plain http. The same check as
    # insecure_control_url, and FLOWHAWK_ALLOW_INSECURE_CONTROL_URL=true silences it.
    def self.plain_http_key_warning(endpoint, api_key, allow = ENV['FLOWHAWK_ALLOW_INSECURE_CONTROL_URL'] == 'true')
      u = URI.parse(endpoint)
      return nil unless u.scheme == 'http' && insecure_control_url(endpoint, api_key, allow)

      "sending the ingest key to http://#{u.host}#{":#{u.port}" if u.port && u.port != u.default_port} over plain http, where anyone on the network can read it: use https, or set FLOWHAWK_ALLOW_INSECURE_CONTROL_URL=true if this is a collector on your private network"
    rescue URI::InvalidURIError
      nil
    end

    attr_reader :status

    def initialize(url, service, version = nil, api_key = nil)
      @url = url.chomp('/')
      @service = service
      @version = version
      @api_key = api_key && !api_key.empty? ? api_key : nil
      @uid = SecureRandom.uuid
      @seq = 0
      @failures = 0
      @status = nil
      @last_warn = nil
      @stopped = false
    end

    def start
      insecure = self.class.insecure_control_url(@url, @api_key)
      if insecure
        warn_once("#{insecure}; remote config is off")
        return
      end
      @thread = Thread.new { run }
    end

    def stop
      @stopped = true
      @thread&.wakeup
    rescue ThreadError
      nil
    end

    # One poll: sends health and the config status, applies a new config. Returns the poll interval the server
    # asks for, or nil.
    def poll
      @seq += 1
      description = { 'service' => @service, 'sdk' => SDK_ID }
      description['version'] = @version if @version
      body = {
        'instance_uid' => @uid,
        'sequence_num' => @seq,
        'agent_description' => description,
        'health' => { 'healthy' => true, 'spans_exported' => State.kept, 'spans_dropped' => State.dropped }
      }
      body['remote_config_status'] = @status if @status
      uri = URI("#{@url}/v1/opamp")
      res = OpenTelemetry::Common::Utilities.untraced do
        Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 3, read_timeout: 3) do |http|
          http.post(uri.request_uri, JSON.generate(body), { 'Content-Type' => 'application/json' }.merge(self.class.auth_headers(@api_key)))
        end
      end
      if res.code == '401'
        raise "HTTP 401: #{@api_key ? 'the ingest key was rejected' : 'set FLOWHAWK_API_KEY to a workspace ingest key'}"
      end
      raise "HTTP #{res.code}" unless res.is_a?(Net::HTTPSuccess)

      msg = res.body.to_s.empty? ? {} : JSON.parse(res.body)
      rc = msg['remote_config']
      if rc.is_a?(Hash) && rc['config_hash'] != State.applied&.config_hash
        h = rc['config_hash']
        begin
          State.applied = Applied.new(h, Config.parse_remote_config(rc['config']))
          @status = { 'last_remote_config_hash' => h, 'status' => 'APPLIED' }
        rescue StandardError => e
          # Keep the previous config; report the failure on the next poll.
          @status = { 'last_remote_config_hash' => h, 'status' => 'FAILED', 'error_message' => e.message[0, 500] }
          warn_once("rejected remote config #{h}: #{e.message}")
        end
      end
      interval = msg['poll_interval_s']
      interval.is_a?(Numeric) ? interval : nil
    end

    private

    def run
      until @stopped
        nxt = 5
        begin
          nxt = poll || nxt
          @failures = 0
        rescue StandardError => e # nothing may escape into the host app
          # Server gone: the last config stays applied (its redaction with it) until it returns. Dropping it would
          # export what the workspace's own redact and drop rules remove; only the defaults apply without a config.
          @failures += 1
          warn_once("control plane unreachable at #{@url}: #{e.message}")
        end
        sleep([1, nxt].max) unless @stopped
      end
    end

    # At most one warning per minute.
    def warn_once(text)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if @last_warn && now - @last_warn < 60

      @last_warn = now
      Kernel.warn("[flowhawk-sdk] #{text}")
    end
  end
end
