# frozen_string_literal: true

# Opt-in offline exporter mapping spin-profiler JSONL captures (schema v1) to
# deterministic Sentry/spinel-telemetry transaction envelopes in a local file.
#
# Never required by default (require "spin_profiler/telemetry_export" explicitly).
# Zero runtime dependencies beyond Ruby stdlib; no network transport, no
# listener, no credential lookup, and strict allowlist redaction.
require "json"
require "securerandom"
require "stringio"
require_relative "../spin_profiler"

module SpinProfiler
  module TelemetryExport
    EXPORT_VERSION = 1
    DEFAULT_ENVIRONMENT = "development"
    DEFAULT_MAX_REQUESTS = 10_000
    DEFAULT_MAX_SPANS_PER_REQUEST = 10_000
    REQUEST_ID_POLICIES = [:omit, :allow, :trace_id].freeze

    # Wire-compatible JSON string and number formatting (matches SpinelTelemetry::Json).
    module JsonEncoder
      HEX_DIGITS = "0123456789abcdef"

      def self.quote_text(text)
        s = text.to_s
        n = s.bytesize
        valid = utf8_bytes?(s, n)
        out = +"\""
        run = 0
        i = 0
        while i < n
          b = s.getbyte(i).to_i
          esc = escape_byte(b, valid)
          unless esc.empty?
            out << s.byteslice(run, i - run).to_s if i > run
            out << esc
            run = i + 1
          end
          i += 1
        end
        out << s.byteslice(run, n - run).to_s if n > run
        out << "\""
        out.force_encoding(Encoding::UTF_8)
        out
      end

      def self.seconds_text(total_us)
        sec, usec = total_us.divmod(1_000_000)
        "#{sec}.#{six_digits(usec)}"
      end

      def self.iso8601(time)
        time.getutc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
      end

      def self.six_digits(n)
        text = n.to_i.to_s
        pad = 6 - text.bytesize
        pad > 0 ? ("0" * pad) + text : text
      end

      def self.escape_byte(b, valid)
        if b == 34
          "\\\""
        elsif b == 92
          "\\\\"
        elsif b == 10
          "\\n"
        elsif b == 13
          "\\r"
        elsif b == 9
          "\\t"
        elsif b < 32 || b == 127
          "\\u00#{HEX_DIGITS.byteslice(b >> 4, 1)}#{HEX_DIGITS.byteslice(b & 15, 1)}"
        elsif b >= 128 && !valid
          "\\ufffd"
        else
          ""
        end
      end

      def self.utf8_bytes?(s, n)
        i = 0
        while i < n
          b = s.getbyte(i).to_i
          if b < 128
            i += 1
          else
            need = utf8_tail(b)
            return false if need == 0 || i + need >= n

            low = 128
            high = 191
            low = 160 if b == 224
            high = 159 if b == 237
            low = 144 if b == 240
            high = 143 if b == 244
            c = s.getbyte(i + 1).to_i
            return false if c < low || c > high

            k = 2
            while k <= need
              c = s.getbyte(i + k).to_i
              return false if c < 128 || c > 191

              k += 1
            end
            i += need + 1
          end
        end
        true
      end

      def self.utf8_tail(b)
        if b >= 194 && b <= 223
          1
        elsif b >= 224 && b <= 239
          2
        elsif b >= 240 && b <= 244
          3
        else
          0
        end
      end
    end

    # Production random hex ID generator.
    class RandomIdGenerator
      def next_event_id = SecureRandom.hex(16)
      def next_trace_id = SecureRandom.hex(16)
      def next_span_id  = SecureRandom.hex(8)
    end

    # Deterministic sequential ID generator for golden tests and reproducible exports.
    class SequenceIdGenerator
      def initialize(event_prefix: "e", trace_prefix: "t", span_prefix: "a")
        @event_n = 0
        @trace_n = 0
        @span_n = 0
        @event_p = hex_prefix(event_prefix, "e")
        @trace_p = hex_prefix(trace_prefix, "1")
        @span_p = hex_prefix(span_prefix, "a")
      end

      def next_event_id
        @event_n += 1
        format("%s%031x", @event_p, @event_n)
      end

      def next_trace_id
        @trace_n += 1
        format("%s%031x", @trace_p, @trace_n)
      end

      def next_span_id
        @span_n += 1
        format("%s%015x", @span_p, @span_n)
      end

      private

      def hex_prefix(ch, fallback)
        s = ch.to_s.downcase
        s.length == 1 && s.match?(/\A[0-9a-f]\z/) ? s : fallback
      end
    end

    # Result of an offline export run.
    class Result
      attr_reader :envelopes, :bytes, :event_count, :request_count, :exported_count,
                  :incomplete_count, :skipped_standalone, :orphans, :corrupt_lines,
                  :unsupported_lines, :dropped_input_events, :dropped_requests,
                  :dropped_spans, :dropped_envelopes, :rejected_request_ids,
                  :truncated

      def initialize(envelopes:, bytes:, event_count:, request_count:, exported_count:,
                     incomplete_count:, skipped_standalone:, orphans:, corrupt_lines:,
                     unsupported_lines:, dropped_input_events:, dropped_requests:,
                     dropped_spans:, dropped_envelopes:, rejected_request_ids:, truncated:)
        @envelopes = envelopes
        @bytes = bytes
        @event_count = event_count
        @request_count = request_count
        @exported_count = exported_count
        @incomplete_count = incomplete_count
        @skipped_standalone = skipped_standalone
        @orphans = orphans
        @corrupt_lines = corrupt_lines
        @unsupported_lines = unsupported_lines
        @dropped_input_events = dropped_input_events
        @dropped_requests = dropped_requests
        @dropped_spans = dropped_spans
        @dropped_envelopes = dropped_envelopes
        @rejected_request_ids = rejected_request_ids
        @truncated = truncated
      end

      def truncated? = @truncated

      def total_dropped
        @dropped_input_events + @dropped_requests + @dropped_spans + @dropped_envelopes
      end

      def payload
        @envelopes.join
      end

      def to_h
        {
          "export_version" => EXPORT_VERSION,
          "event_schema" => SCHEMA,
          "exported_count" => @exported_count,
          "request_count" => @request_count,
          "bytes" => @bytes,
          "incomplete_count" => @incomplete_count,
          "skipped_standalone" => @skipped_standalone,
          "event_count" => @event_count,
          "orphans" => @orphans,
          "corrupt_lines" => @corrupt_lines,
          "unsupported_lines" => @unsupported_lines,
          "rejected_request_ids" => @rejected_request_ids,
          "truncated" => @truncated,
          "dropped" => {
            "input_events" => @dropped_input_events,
            "requests" => @dropped_requests,
            "spans" => @dropped_spans,
            "envelopes" => @dropped_envelopes
          }
        }
      end
    end

    # Internal span/transaction structs built while replaying JSONL events.
    RecordedSpan = Struct.new(
      :span_id, :parent_span_id, :op, :description, :origin,
      :start_t, :end_t, :status, :data
    )

    OpenFrame = Struct.new(
      :raw_span, :kind, :span_id, :parent_span_id, :start_t,
      :method, :route, :name, :operation, :statement, :cache, :depth, :source,
      :request_id, :dropped
    )

    ActiveTx = Struct.new(
      :run, :pid, :lane, :raw_span, :trace_id, :span_id, :parent_span_id,
      :method, :route, :start_t, :request_id, :spans, :spans_recorded,
      :dropped_spans, :abandoned_children, :incomplete
    )

    FinishedTx = Struct.new(
      :run, :pid, :lane, :raw_span, :trace_id, :span_id, :parent_span_id,
      :method, :route, :start_t, :end_t, :status, :outcome, :request_id,
      :spans, :dropped_spans, :abandoned_children, :orphaned_start, :incomplete
    )

    LaneState = Struct.new(:run, :pid, :lane_id, :stack, :txs, :last_t, :standalone_depth)

    # Exact HTTP status -> span status mapping (matches SpinelTelemetry::Span.status_for_http).
    def self.status_for_http(code)
      c = code.to_i
      if c >= 200 && c <= 299
        "ok"
      elsif c == 400
        "invalid_argument"
      elsif c == 401
        "unauthenticated"
      elsif c == 403
        "permission_denied"
      elsif c == 404
        "not_found"
      elsif c == 409
        "already_exists"
      elsif c == 429
        "resource_exhausted"
      elsif c == 499
        "cancelled"
      elsif c == 500
        "internal_error"
      elsif c == 501
        "unimplemented"
      elsif c == 503
        "unavailable"
      elsif c == 504
        "deadline_exceeded"
      else
        ""
      end
    end

    # Exact UUID -> 32 lowercase hex trace_id conversion (matches SpinelTelemetry::Client.trace_id_for).
    def self.trace_id_for(text)
      s = text.to_s
      out = +""
      i = 0
      n = s.bytesize
      while i < n
        b = s.getbyte(i).to_i
        if b >= 48 && b <= 57
          out << s.byteslice(i, 1).to_s
        elsif (b >= 65 && b <= 70) || (b >= 97 && b <= 102)
          out << JsonEncoder::HEX_DIGITS.byteslice((b & 7) + 9, 1).to_s
        elsif b != 45
          return ""
        end
        i += 1
      end
      out.bytesize == 32 ? out : ""
    end

    # Parse an optional public DSN, stripping any secret password component.
    # Returns [public_dsn_text, public_key] or [nil, nil] when omitted.
    def self.sanitize_dsn(dsn_text)
      return [nil, nil] if dsn_text.nil? || dsn_text.to_s.empty?

      s = dsn_text.to_s.strip
      unless s.start_with?("http://") || s.start_with?("https://")
        raise ArgumentError, "DSN must start with http:// or https://"
      end

      scheme_end = s.index("://")
      scheme = s[0, scheme_end]
      rest = s[(scheme_end + 3)..]
      at = rest.index("@")
      raise ArgumentError, "DSN must include a public key before @" if at.nil? || at == 0

      userinfo = rest[0, at]
      host_and_path = rest[(at + 1)..]
      raise ArgumentError, "DSN host/project path is missing" if host_and_path.nil? || host_and_path.empty?
      if host_and_path.include?("?") || host_and_path.include?("#") || host_and_path.match?(/\s/)
        raise ArgumentError, "DSN must not contain query strings, fragments, or whitespace"
      end

      colon = userinfo.index(":")
      public_key = colon ? userinfo[0, colon] : userinfo
      raise ArgumentError, "DSN public key is invalid" unless public_key.match?(/\A[A-Za-z0-9._-]{1,64}\z/)

      ["#{scheme}://#{public_key}@#{host_and_path}", public_key]
    end

    # Sanitize user-configured metadata (environment, release) while preserving valid UTF-8.
    # Drops control characters, quotes, backslashes, URLs, and obvious credential tokens.
    def self.sanitize_metadata(text, max_chars: 64, fallback: "")
      return fallback if text.nil? || !text.is_a?(String) || text.empty?

      s = text.dup
      unless JsonEncoder.utf8_bytes?(s, s.bytesize)
        return fallback
      end
      s.force_encoding(Encoding::UTF_8)
      return fallback if s.include?("://")

      out = +""
      count = 0
      s.each_char do |ch|
        ord = ch.ord
        next if ord < 32 || ord == 127 || ch == "\"" || ch == "\\"

        out << ch
        count += 1
        break if count >= max_chars
      end
      return fallback if out.empty?
      return fallback if Sanitize.sensitive_segment?(out)

      out
    end

    # Strict validation for explicitly permitted request IDs (printable ASCII token, max 64 chars).
    def self.sanitize_request_id(text)
      return nil if text.nil? || !text.is_a?(String) || text.empty?
      return nil if text.length > 64
      return nil unless text.match?(/\A[A-Za-z0-9._:-]+\z/)
      return nil if text.include?("://") || text.include?("@") || text.include?("=")

      TOKEN_PREFIXES.each do |prefix|
        return nil if text.start_with?(prefix)
      end
      text
    end

    def self.export_file(input_path, output_path, **options)
      result = from_file(input_path, **options)
      write_envelopes(output_path, result.payload)
      result
    end

    def self.write_envelopes(output_path, payload)
      File.open(output_path, File::WRONLY | File::CREAT | File::TRUNC, 0o600, binmode: true) do |f|
        f.chmod(0o600) # an existing file keeps its old mode through O_TRUNC
        f.write(payload)
      end
    end

    def self.from_file(path, **options)
      File.open(path, "r:UTF-8") { |io| from_io(io, **options) }
    end

    def self.from_jsonl(text, **options)
      from_io(StringIO.new(text), **options)
    end

    def self.from_io(io,
                     environment: DEFAULT_ENVIRONMENT,
                     release: "",
                     dsn: nil,
                     origin_time: nil,
                     clock: nil,
                     id_generator: nil,
                     request_id_policy: :omit,
                     request_id_resolver: nil,
                     max_bytes: nil,
                     max_export_bytes: DEFAULT_MAX_EXPORT_BYTES,
                     max_requests: DEFAULT_MAX_REQUESTS,
                     max_spans_per_request: DEFAULT_MAX_SPANS_PER_REQUEST)
      exporter = Exporter.new(
        environment: environment,
        release: release,
        dsn: dsn,
        origin_time: origin_time,
        clock: clock,
        id_generator: id_generator,
        request_id_policy: request_id_policy,
        request_id_resolver: request_id_resolver,
        max_export_bytes: max_export_bytes,
        max_requests: max_requests,
        max_spans_per_request: max_spans_per_request
      )
      bytes_read = 0
      io.each_line do |line|
        if max_bytes && bytes_read + line.bytesize > max_bytes
          exporter.count_dropped_input_event
          next
        end
        bytes_read += line.bytesize
        exporter.ingest_line(line)
      end
      exporter.finish!
    end

    class Exporter
      def initialize(environment: DEFAULT_ENVIRONMENT,
                     release: "",
                     dsn: nil,
                     origin_time: nil,
                     clock: nil,
                     id_generator: nil,
                     request_id_policy: :omit,
                     request_id_resolver: nil,
                     max_export_bytes: DEFAULT_MAX_EXPORT_BYTES,
                     max_requests: DEFAULT_MAX_REQUESTS,
                     max_spans_per_request: DEFAULT_MAX_SPANS_PER_REQUEST)
        policy = request_id_policy.to_sym
        unless REQUEST_ID_POLICIES.include?(policy)
          raise ArgumentError, "unsupported request_id_policy '#{request_id_policy}' (expected omit, allow, or trace_id)"
        end
        if max_export_bytes && max_export_bytes <= 0
          raise ArgumentError, "max_export_bytes must be positive"
        end

        @environment = TelemetryExport.sanitize_metadata(environment, max_chars: 64, fallback: DEFAULT_ENVIRONMENT)
        @release = TelemetryExport.sanitize_metadata(release, max_chars: 128, fallback: "")
        @dsn_text, @public_key = TelemetryExport.sanitize_dsn(dsn)
        @clock = clock || -> { Time.now.getutc }
        @origin_time = origin_time || read_clock
        @origin_us = @origin_time.to_i * 1_000_000 + @origin_time.usec
        @ids = id_generator || RandomIdGenerator.new
        @request_id_policy = policy
        @request_id_resolver = request_id_resolver
        @max_export_bytes = max_export_bytes
        @max_requests = max_requests
        @max_spans_per_request = max_spans_per_request

        @lanes = {}
        @tx_ring = []
        @tx_ring_head = 0
        @dropped_requests = 0

        @event_count = 0
        @orphans = 0
        @corrupt_lines = 0
        @unsupported_lines = 0
        @dropped_input_events = 0
        @dropped_spans = 0
        @skipped_standalone = 0
        @rejected_request_ids = 0
        @finished = false
      end

      def count_dropped_input_event
        @dropped_input_events += 1
      end

      def ingest_line(raw)
        stripped = raw.strip
        return if stripped.empty? || stripped.start_with?("#")

        rec = JSON.parse(stripped)
        unless rec.is_a?(Hash)
          @corrupt_lines += 1
          return
        end
        if rec["v"] != SCHEMA
          @unsupported_lines += 1
          return
        end
        kind = rec["kind"]
        unless kind.is_a?(String)
          @corrupt_lines += 1
          return
        end

        @event_count += 1
        return if kind == "hello"

        run = Sanitize.run_id(rec["run"])
        pid = Sanitize.int_or(rec["pid"], 0)
        lane_id = Sanitize.int_or(rec["lane"], 0)
        span = Sanitize.int_or(rec["span"], 0)
        t = Sanitize.int_or(rec["t"], 0)
        t = 0 if t < 0
        dur = Sanitize.int_or(rec["dur"], -1)

        ln = lane_for(run, pid, lane_id)
        ln.last_t = t if t > ln.last_t

        case kind
        when "request.start"
          method = Sanitize.method_ok(rec["method"])
          route = Sanitize.route_ok(rec["route"])
          req_id = resolve_request_id(rec, run, pid, lane_id, span)
          open_frame(ln, "request", span, t, method, route, "", "", -1, "", 0, "", req_id)
        when "phase.start"
          name = Sanitize.ident(rec["name"], 64, "other")
          open_frame(ln, "phase", span, t, "", "", name, "", -1, "", 0, "", "")
        when "query.start"
          op = Sanitize.operation_ok(rec["operation"])
          stmt = Sanitize.int_or(rec["statement"], -1)
          cache = Sanitize.cache_ok(rec["cache"])
          src = Sanitize.source_ok(rec["source"])
          open_frame(ln, "query", span, t, "", "", "", op, stmt, cache, 0, src, "")
        when "transaction.start"
          depth = Sanitize.int_or(rec["depth"], 1)
          depth = 1 if depth < 1
          src = Sanitize.source_ok(rec["source"])
          open_frame(ln, "transaction", span, t, "", "", "", "", -1, "", depth, src, "")
        when "request.finish"
          status = Sanitize.int_or(rec["status"], 0)
          status = 0 if status < 0 || status > 999
          outcome = report_outcome(rec["outcome"])
          req_id = resolve_request_id(rec, run, pid, lane_id, span)
          unless close_frame(ln, "request", span, t, status, outcome, -1, req_id)
            method = Sanitize.method_ok(rec["method"])
            route = Sanitize.route_ok(rec["route"])
            start_t = dur >= 0 ? [t - dur, 0].max : t
            trace_id = trace_id_for_request(req_id, nil)
            span_id = @ids.next_span_id
            push_finished_tx(
              FinishedTx.new(
                run, pid, lane_id, span, trace_id, span_id, "",
                method, route, start_t, t < start_t ? start_t : t,
                status, outcome, req_id, [], 0, 0, true, true
              )
            )
          end
        when "phase.finish"
          close_frame(ln, "phase", span, t, 0, report_outcome(rec["outcome"]))
        when "query.finish"
          rows = Sanitize.int_or(rec["rows"], -1)
          rows = -1 if rows < -1
          close_frame(ln, "query", span, t, 0, report_outcome(rec["outcome"]), rows)
        when "transaction.finish"
          close_frame(ln, "transaction", span, t, 0, report_outcome(rec["outcome"]))
        else
          @unsupported_lines += 1
        end
      rescue JSON::ParserError
        @corrupt_lines += 1
      end

      def finish!
        return @result if @finished

        @finished = true
        @lanes.each_value do |ln|
          while !ln.stack.empty?
            finish_top(ln, ln.last_t, 0, "incomplete")
          end
        end

        txs = ordered_txs
        sent_at = read_clock
        envelopes = []
        total_bytes = 0
        dropped_envelopes = 0
        truncated = @dropped_input_events > 0 || @dropped_requests > 0 || @dropped_spans > 0

        txs.each do |tx|
          env = format_transaction_envelope(tx, sent_at)
          if @max_export_bytes && total_bytes + env.bytesize > @max_export_bytes
            dropped_envelopes += 1
            truncated = true
            next
          end
          envelopes << env
          total_bytes += env.bytesize
        end

        incomplete_count = txs.count(&:incomplete)
        @result = Result.new(
          envelopes: envelopes,
          bytes: total_bytes,
          event_count: @event_count,
          request_count: txs.length,
          exported_count: envelopes.length,
          incomplete_count: incomplete_count,
          skipped_standalone: @skipped_standalone,
          orphans: @orphans,
          corrupt_lines: @corrupt_lines,
          unsupported_lines: @unsupported_lines,
          dropped_input_events: @dropped_input_events,
          dropped_requests: @dropped_requests,
          dropped_spans: @dropped_spans,
          dropped_envelopes: dropped_envelopes,
          rejected_request_ids: @rejected_request_ids,
          truncated: truncated
        )
      end

      private

      def read_clock
        @clock.respond_to?(:call) ? @clock.call : @clock.now
      end

      def lane_for(run, pid, lane_id)
        key = [run, pid, lane_id]
        @lanes[key] ||= LaneState.new(run, pid, lane_id, [], [], 0, 0)
      end

      def report_outcome(val)
        return "incomplete" if val == "incomplete"

        Sanitize.outcome_ok(val)
      end

      def resolve_request_id(rec, run, pid, lane_id, span)
        return "" if @request_id_policy == :omit

        raw = rec["request_id"]
        if (raw.nil? || raw.to_s.empty?) && @request_id_resolver
          raw = if @request_id_resolver.respond_to?(:call)
                  @request_id_resolver.call(run: run, pid: pid, lane: lane_id, span: span)
                elsif @request_id_resolver.is_a?(Hash)
                  @request_id_resolver[[run, pid, lane_id, span]] || @request_id_resolver[span]
                end
        end
        return "" if raw.nil? || (raw.is_a?(String) && raw.empty?)

        cleaned = TelemetryExport.sanitize_request_id(raw)
        if cleaned.nil?
          @rejected_request_ids += 1
          return ""
        end
        cleaned
      end

      def trace_id_for_request(req_id, parent_tx)
        return parent_tx.trace_id if parent_tx

        if @request_id_policy == :trace_id && !req_id.empty?
          derived = TelemetryExport.trace_id_for(req_id)
          return derived unless derived.empty?
        end
        @ids.next_trace_id
      end

      def open_frame(ln, kind, raw_span, t, method, route, name, operation, statement, cache, depth, source, req_id)
        if kind == "request"
          parent_tx = ln.txs.last
          trace_id = trace_id_for_request(req_id, parent_tx)
          span_id = @ids.next_span_id
          parent_span_id = parent_tx ? parent_tx.span_id : ""
          ln.stack << OpenFrame.new(
            raw_span, kind, span_id, parent_span_id, t,
            method, route, "", "", -1, "", 0, "", req_id, false
          )
          ln.txs << ActiveTx.new(
            ln.run, ln.pid, ln.lane_id, raw_span, trace_id, span_id, parent_span_id,
            method, route, t, req_id, [], 0, 0, 0, false
          )
          return
        end

        cur_tx = ln.txs.last
        if cur_tx.nil?
          # Standalone query/transaction outside a request: track stack cleanly without
          # fabricating an HTTP transaction envelope.
          ln.standalone_depth += 1 if kind == "transaction"
          ln.stack << OpenFrame.new(
            raw_span, kind, "", "", t, "", "", name, operation, statement, cache, depth, source, "", true
          )
          return
        end

        if cur_tx.spans_recorded >= @max_spans_per_request
          @dropped_spans += 1
          cur_tx.dropped_spans += 1
          cur_tx.incomplete = true
          ln.stack << OpenFrame.new(
            raw_span, kind, "", "", t, "", "", name, operation, statement, cache, depth, source, "", true
          )
          return
        end

        cur_tx.spans_recorded += 1
        parent_frame = nearest_recorded_parent(ln, cur_tx)
        span_id = @ids.next_span_id
        parent_span_id = parent_frame ? parent_frame.span_id : cur_tx.span_id
        ln.stack << OpenFrame.new(
          raw_span, kind, span_id, parent_span_id, t,
          "", "", name, operation, statement, cache, depth, source, "", false
        )
      end

      def nearest_recorded_parent(ln, cur_tx)
        i = ln.stack.length - 1
        while i >= 0
          f = ln.stack[i]
          return f unless f.dropped || f.span_id.empty?

          i -= 1
        end
        nil
      end

      def close_frame(ln, kind, raw_span, t, status, outcome, rows = -1, finish_req_id = "")
        i = ln.stack.length - 1
        if raw_span > 0
          while i >= 0 && !(ln.stack[i].kind == kind && ln.stack[i].raw_span == raw_span)
            i -= 1
          end
        else
          while i >= 0 && ln.stack[i].kind != kind
            i -= 1
          end
        end

        if i < 0
          @orphans += 1
          return false
        end

        # Overlapping leaf queries can finish out of LIFO order without abandoning siblings.
        if kind == "query" && raw_span > 0 && i < ln.stack.length - 1 &&
           ln.stack[(i + 1)..].all? { |f| f.kind == "query" }
          o = ln.stack.delete_at(i)
          finish_frame(ln, o, t, status, outcome, rows, finish_req_id)
          return true
        end

        abandoned = ln.stack.length - 1 - i
        if abandoned > 0
          cur_tx = ln.txs.last
          cur_tx.abandoned_children += abandoned if cur_tx && !ln.stack[i].dropped
          abandoned.times { finish_top(ln, t, 0, "incomplete") }
        end
        finish_top(ln, t, status, outcome, rows, finish_req_id)
        true
      end

      def finish_top(ln, t, status, outcome, rows = -1, finish_req_id = "")
        o = ln.stack.pop
        finish_frame(ln, o, t, status, outcome, rows, finish_req_id)
      end

      def finish_frame(ln, o, t, status, outcome, rows = -1, finish_req_id = "")
        end_t = t < o.start_t ? o.start_t : t

        if o.kind == "request"
          tx = ln.txs.pop
          return unless tx

          req_id = tx.request_id.empty? ? finish_req_id : tx.request_id
          trace_id = tx.trace_id
          if @request_id_policy == :trace_id && tx.request_id.empty? && !req_id.empty? && tx.parent_span_id.empty?
            derived = TelemetryExport.trace_id_for(req_id)
            trace_id = derived unless derived.empty?
          end
          inc = tx.incomplete || outcome == "incomplete" || tx.dropped_spans > 0 || tx.abandoned_children > 0
          push_finished_tx(
            FinishedTx.new(
              tx.run, tx.pid, tx.lane, tx.raw_span, trace_id, tx.span_id, tx.parent_span_id,
              tx.method, tx.route, tx.start_t, end_t, status, outcome, req_id,
              tx.spans, tx.dropped_spans, tx.abandoned_children, false, inc
            )
          )
          return
        end

        if o.dropped
          if ln.txs.empty?
            if o.kind == "transaction"
              ln.standalone_depth -= 1 if ln.standalone_depth > 0
              @skipped_standalone += 1 if ln.standalone_depth == 0
            elsif o.kind == "query" && ln.standalone_depth == 0
              @skipped_standalone += 1
            end
          end
          return
        end

        cur_tx = ln.txs.last
        return unless cur_tx

        cur_tx.incomplete = true if outcome == "incomplete"
        cur_tx.spans << build_recorded_span(o, end_t, outcome, rows)
      end

      def build_recorded_span(o, end_t, outcome, rows)
        data = []
        span_status = span_status_for_outcome(outcome)

        case o.kind
        when "phase"
          op = "app.phase"
          desc = o.name
          origin = "auto.phase.spin_profiler"
          data << ["profiler.phase", :text, o.name]
        when "query"
          op = "db.sql.query"
          stmt_label = o.statement > 0 ? "stmt##{o.statement}" : "stmt#overflow"
          desc = "#{o.operation} #{stmt_label}"
          origin = "auto.db.spinoff"
          data << ["db.operation", :text, o.operation]
          data << ["db.statement_id", :int, o.statement] if o.statement > 0
          data << ["db.cache", :text, o.cache] unless o.cache.empty?
          data << ["db.rows", :int, rows] if rows >= 0
          data << ["code.filepath", :text, o.source] unless o.source.empty?
        when "transaction"
          op = "db.transaction"
          desc = "transaction depth=#{o.depth}"
          origin = "auto.db.spinoff"
          data << ["db.transaction.depth", :int, o.depth]
          data << ["code.filepath", :text, o.source] unless o.source.empty?
        else
          op = "profiler.span"
          desc = o.kind
          origin = "auto.spin_profiler"
        end

        if outcome == "incomplete"
          data << ["profiler.incomplete", :bool, true]
        elsif outcome != "ok"
          data << ["profiler.outcome", :text, outcome]
        end

        RecordedSpan.new(
          o.span_id, o.parent_span_id, op, desc, origin,
          o.start_t, end_t, span_status, data
        )
      end

      def span_status_for_outcome(outcome)
        case outcome
        when "ok" then "ok"
        when "error" then "internal_error"
        when "halted" then "cancelled"
        when "rollback", "incomplete" then "aborted"
        else "unknown"
        end
      end

      def tx_status_for(tx)
        if tx.outcome == "ok" && tx.status > 0
          TelemetryExport.status_for_http(tx.status)
        else
          span_status_for_outcome(tx.outcome)
        end
      end

      def push_finished_tx(tx)
        if @max_requests <= 0
          @dropped_requests += 1
          return
        end
        if @tx_ring.length < @max_requests
          @tx_ring << tx
        else
          @tx_ring[@tx_ring_head] = tx
          @tx_ring_head += 1
          @tx_ring_head = 0 if @tx_ring_head >= @max_requests
          @dropped_requests += 1
        end
      end

      def ordered_txs
        n = @tx_ring.length
        return [] if n == 0
        return @tx_ring.dup if @tx_ring_head == 0

        @tx_ring[@tx_ring_head, n - @tx_ring_head] + @tx_ring[0, @tx_ring_head]
      end

      def format_transaction_envelope(tx, sent_at)
        event_id = @ids.next_event_id
        tx_name = "#{tx.method} #{tx.route}"
        body = format_transaction_json(tx, event_id, tx_name)

        out = +"{\"event_id\":"
        out << JsonEncoder.quote_text(event_id)
        out << ",\"sent_at\":"
        out << JsonEncoder.quote_text(JsonEncoder.iso8601(sent_at))
        if @dsn_text
          out << ",\"dsn\":"
          out << JsonEncoder.quote_text(@dsn_text)
        end
        out << ",\"trace\":{\"trace_id\":"
        out << JsonEncoder.quote_text(tx.trace_id)
        if @public_key
          out << ",\"public_key\":"
          out << JsonEncoder.quote_text(@public_key)
        end
        out << ",\"environment\":"
        out << JsonEncoder.quote_text(@environment)
        unless @release.empty?
          out << ",\"release\":"
          out << JsonEncoder.quote_text(@release)
        end
        out << ",\"transaction\":"
        out << JsonEncoder.quote_text(tx_name)
        out << ",\"sampled\":\"true\"}}\n"

        out << "{\"type\":\"transaction\",\"content_type\":\"application/json\",\"length\":"
        out << body.bytesize.to_s
        out << "}\n"
        out << body
        out << "\n"
        out.force_encoding(Encoding::UTF_8)
        out
      end

      def format_transaction_json(tx, event_id, tx_name)
        source = (tx.route == "(unmatched)" || tx.route == "(other)" || tx.route == "(redacted)") ? "url" : "route"
        status_str = tx_status_for(tx)

        tx_data = []
        tx_data << ["http.response.status_code", :int, tx.status] if tx.status > 0
        tx_data << ["profiler.incomplete", :bool, true] if tx.incomplete
        tx_data << ["profiler.dropped_spans", :int, tx.dropped_spans] if tx.dropped_spans > 0
        tx_data << ["profiler.abandoned_children", :int, tx.abandoned_children] if tx.abandoned_children > 0
        tx_data << ["profiler.orphaned_start", :bool, true] if tx.orphaned_start
        tx_data << ["profiler.outcome", :text, tx.outcome] if tx.outcome != "ok"

        out = +"{\"event_id\":"
        out << JsonEncoder.quote_text(event_id)
        out << ",\"type\":\"transaction\",\"platform\":\"ruby\",\"timestamp\":"
        out << JsonEncoder.seconds_text(@origin_us + tx.end_t)
        out << ",\"start_timestamp\":"
        out << JsonEncoder.seconds_text(@origin_us + tx.start_t)
        out << ",\"environment\":"
        out << JsonEncoder.quote_text(@environment)
        unless @release.empty?
          out << ",\"release\":"
          out << JsonEncoder.quote_text(@release)
        end
        out << ",\"transaction\":"
        out << JsonEncoder.quote_text(tx_name)
        out << ",\"transaction_info\":{\"source\":"
        out << JsonEncoder.quote_text(source)
        out << "},\"contexts\":{\"trace\":{\"trace_id\":"
        out << JsonEncoder.quote_text(tx.trace_id)
        out << ",\"span_id\":"
        out << JsonEncoder.quote_text(tx.span_id)
        unless tx.parent_span_id.empty?
          out << ",\"parent_span_id\":"
          out << JsonEncoder.quote_text(tx.parent_span_id)
        end
        out << ",\"op\":\"http.server\""
        unless status_str.empty?
          out << ",\"status\":"
          out << JsonEncoder.quote_text(status_str)
        end
        out << ",\"origin\":\"auto.http.spin_profiler\",\"data\":"
        out << format_data_json(tx_data)
        out << "}}"
        unless tx.request_id.empty?
          out << ",\"tags\":{\"request_id\":"
          out << JsonEncoder.quote_text(tx.request_id)
          out << "}"
        end
        out << ",\"request\":{\"method\":"
        out << JsonEncoder.quote_text(tx.method)
        out << ",\"url\":"
        out << JsonEncoder.quote_text(tx.route)
        out << "},\"spans\":["
        tx.spans.each_with_index do |sp, idx|
          out << "," if idx > 0
          out << format_span_json(tx.trace_id, sp)
        end
        out << "]}"
        out.force_encoding(Encoding::UTF_8)
        out
      end

      def format_span_json(trace_id, sp)
        out = +"{\"trace_id\":"
        out << JsonEncoder.quote_text(trace_id)
        out << ",\"span_id\":"
        out << JsonEncoder.quote_text(sp.span_id)
        unless sp.parent_span_id.empty?
          out << ",\"parent_span_id\":"
          out << JsonEncoder.quote_text(sp.parent_span_id)
        end
        out << ",\"start_timestamp\":"
        out << JsonEncoder.seconds_text(@origin_us + sp.start_t)
        out << ",\"timestamp\":"
        out << JsonEncoder.seconds_text(@origin_us + sp.end_t)
        out << ",\"description\":"
        out << JsonEncoder.quote_text(sp.description)
        out << ",\"op\":"
        out << JsonEncoder.quote_text(sp.op)
        unless sp.status.empty?
          out << ",\"status\":"
          out << JsonEncoder.quote_text(sp.status)
        end
        unless sp.origin.empty?
          out << ",\"origin\":"
          out << JsonEncoder.quote_text(sp.origin)
        end
        out << ",\"data\":"
        out << format_data_json(sp.data)
        out << "}"
        out
      end

      def format_data_json(entries)
        out = +"{"
        entries.each_with_index do |(k, kind, val), idx|
          out << "," if idx > 0
          out << JsonEncoder.quote_text(k)
          out << ":"
          case kind
          when :text
            out << JsonEncoder.quote_text(val)
          when :int
            out << val.to_i.to_s
          when :bool
            out << (val ? "true" : "false")
          end
        end
        out << "}"
        out
      end
    end
  end
end
