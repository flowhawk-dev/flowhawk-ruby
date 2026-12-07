# frozen_string_literal: true

# SQL comment tags (sqlcommenter format) for query insights: the flow, step and service that sent a query, and
# the traceparent on sampled traces only, appended as a trailing comment. Same as the Node and Python SDKs. The
# Flowhawk collector reads them from pg_stat_activity, so database load and lock waits split by flow
# (docs/spec/product/query-insights.md). Queries sent through the pg and mysql2 gems (so ActiveRecord too) are
# tagged automatically; Flowhawk.tag_sql tags a query for any other driver.
module Flowhawk
  module SqlComment
    TAGGED = %r{/\*[^*]*='[^*]*\*/\s*;?\s*\z}
    SEMI = /\s*;\s*\z/
    # encodeURIComponent leaves these as they are.
    UNRESERVED = /[^A-Za-z0-9\-_.!~*'()]/
    @enabled = true
    @service = ''

    class << self
      # Turns the tags on or off and sets the service name they carry (init does this).
      def set(enabled, service)
        @enabled = enabled
        @service = service.to_s
      end

      # encodeURIComponent, then single quotes escaped (sqlcommenter).
      def enc(v)
        v.to_s.b.gsub(UNRESERVED) { |c| format('%%%02X', c.ord) }.gsub("'", "\\\\'")
      end

      # The comment for a context, e.g. /*flow='checkout',service='api',step='pay'*/, or "" outside a flow and trace.
      def comment(ctx = OpenTelemetry::Context.current)
        fs = Flows.of_context(ctx)
        tags = []
        tags << ['flow', fs.flow] if fs
        tags << ['service', @service] unless @service.empty?
        tags << ['step', fs.step] if fs
        sc = OpenTelemetry::Trace.current_span(ctx).context
        if sc.valid? && TailSampler.trace_hash(sc.trace_id) < State.rate_for(fs&.flow)
          tags << ['traceparent', "00-#{sc.hex_trace_id}-#{sc.hex_span_id}-0#{sc.trace_flags.sampled? ? 1 : 0}"]
        end
        return '' if !fs && tags.size < 2 # only the service name: not worth changing the query text

        "/*#{tags.map { |k, v| "#{k}='#{enc(v)}'" }.join(',')}*/"
      end

      # Appends the comment tags to a query, before a trailing semicolon. A query that already has tags, or tags
      # turned off (FLOWHAWK_SQL_COMMENTS=off), is left as it is.
      def tag(sql, ctx = OpenTelemetry::Context.current)
        return sql unless @enabled && sql.is_a?(String) && !TAGGED.match?(sql)

        c = comment(ctx)
        return sql if c.empty?

        m = SEMI.match(sql)
        m ? "#{m.pre_match} #{c};" : "#{sql} #{c}"
      rescue StandardError
        sql # never break a query
      end

      # Tags every query sent through the pg and mysql2 gems, when the app uses them.
      def instrument
        if defined?(::PG::Connection) && !(::PG::Connection < PgTags)
          ::PG::Connection.prepend(PgTags)
        end
        ::Mysql2::Client.prepend(Mysql2Tags) if defined?(::Mysql2::Client) && !(::Mysql2::Client < Mysql2Tags)
      end
    end

    # Plain query text only: prepared statements (prepare / exec_prepared) keep their text.
    module PgTags
      %i[exec async_exec sync_exec exec_params async_exec_params sync_exec_params query send_query send_query_params].each do |m|
        define_method(m) { |sql, *args, **kw, &blk| super(SqlComment.tag(sql), *args, **kw, &blk) }
      end
    end

    module Mysql2Tags
      def query(sql, *args, **kw, &blk)
        super(SqlComment.tag(sql), *args, **kw, &blk)
      end
    end
  end
end
