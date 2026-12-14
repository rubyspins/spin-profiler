# CRuby offline report builder for saved local JSONL captures.
# Re-applies allowlist/redaction and uses interval union for exclusive phase time.
require "json"
require_relative "../spin_profiler"

module SpinProfiler
  class Report
    DEFAULT_MAX_REQUESTS = 10_000
    DEFAULT_MAX_SPANS_PER_REQUEST = 10_000

    attr_reader :requests, :standalone, :event_count, :orphans, :corrupt_lines,
                :unsupported_lines, :dropped_events, :dropped_requests,
                :dropped_spans, :dropped_routes, :dropped_statements

    def self.from_file(path, max_bytes: nil, max_requests: DEFAULT_MAX_REQUESTS,
                       max_spans_per_request: DEFAULT_MAX_SPANS_PER_REQUEST)
      File.open(path, "r:UTF-8") do |io|
        from_io(io, max_bytes: max_bytes, max_requests: max_requests,
                    max_spans_per_request: max_spans_per_request)
      end
    end

    def self.from_jsonl(text, max_bytes: nil, max_requests: DEFAULT_MAX_REQUESTS,
                        max_spans_per_request: DEFAULT_MAX_SPANS_PER_REQUEST)
      require "stringio"
      from_io(StringIO.new(text), max_bytes: max_bytes, max_requests: max_requests,
                                  max_spans_per_request: max_spans_per_request)
    end

    def self.from_io(io, max_bytes: nil, max_requests: DEFAULT_MAX_REQUESTS,
                     max_spans_per_request: DEFAULT_MAX_SPANS_PER_REQUEST)
      builder = new(max_requests: max_requests, max_spans_per_request: max_spans_per_request)
      bytes_read = 0
      io.each_line do |line|
        if max_bytes && bytes_read + line.bytesize > max_bytes
          builder.count_dropped_event
          next
        end
        bytes_read += line.bytesize
        builder.ingest_line(line)
      end
      builder.finish!
      builder
    end

    class LaneState
      attr_reader :run, :pid, :lane_id, :stack, :requests
      attr_accessor :standalone, :last_t

      def initialize(run, pid, lane_id)
        @run = run
        @pid = pid
        @lane_id = lane_id
        @stack = []
        @requests = []
        @standalone = nil
        @last_t = 0
      end
    end

    def initialize(max_requests: DEFAULT_MAX_REQUESTS,
                   max_spans_per_request: DEFAULT_MAX_SPANS_PER_REQUEST)
      @max_requests = max_requests
      @max_spans_per_request = max_spans_per_request
      @request_ring = RequestRing.new(@max_requests)
      @standalone_ring = StandaloneRing.new(@max_requests)
      @lanes = {}
      @event_count = 0
      @orphans = 0
      @corrupt_lines = 0
      @unsupported_lines = 0
      @dropped_events = 0
      @dropped_spans = 0
      @dropped_routes = 0
      @dropped_statements = 0
      @finished = false
    end

    def count_dropped_event
      @dropped_events += 1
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
      parent = Sanitize.int_or(rec["parent"], 0)
      t = Sanitize.int_or(rec["t"], 0)
      dur = Sanitize.int_or(rec["dur"], -1)

      ln = lane_for(run, pid, lane_id)
      ln.last_t = t if t > ln.last_t

      case kind
      when "request.start"
        method = Sanitize.method_ok(rec["method"])
        route = Sanitize.route_ok(rec["route"])
        open_span(ln, "request", span, parent, t, method, route, "", "", -1, "", 0, "")
      when "phase.start"
        name = Sanitize.ident(rec["name"], 64, "other")
        open_span(ln, "phase", span, parent, t, "", "", name, "", -1, "", 0, "")
      when "query.start"
        op = Sanitize.operation_ok(rec["operation"])
        stmt = Sanitize.int_or(rec["statement"], -1)
        cache = Sanitize.cache_ok(rec["cache"])
        src = Sanitize.source_ok(rec["source"])
        open_span(ln, "query", span, parent, t, "", "", "", op, stmt, cache, 0, src)
      when "transaction.start"
        depth = Sanitize.int_or(rec["depth"], 1)
        src = Sanitize.source_ok(rec["source"])
        open_span(ln, "transaction", span, parent, t, "", "", "", "", -1, "", depth, src)
      when "request.finish"
        status = Sanitize.int_or(rec["status"], 0)
        status = 0 if status < 0 || status > 999
        outcome = report_outcome(rec["outcome"])
        unless close_span(ln, "request", span, t, status, outcome)
          # Orphaned request finish (e.g. start lost to rotation): record partial incomplete request.
          method = Sanitize.method_ok(rec["method"])
          route = Sanitize.route_ok(rec["route"])
          elapsed = dur >= 0 ? dur : 0
          @request_ring.push(
            RequestReport.new(
              run, pid, lane_id, span, parent, method, route, status, outcome, true,
              elapsed, [], 0, 0, 0, -1, -1, 0, 0
            )
          )
        end
      when "phase.finish"
        close_span(ln, "phase", span, t, 0, report_outcome(rec["outcome"]))
      when "query.finish"
        rows = Sanitize.int_or(rec["rows"], -1)
        rows = -1 if rows < -1
        close_span(ln, "query", span, t, 0, report_outcome(rec["outcome"]), rows)
      when "transaction.finish"
        close_span(ln, "transaction", span, t, 0, report_outcome(rec["outcome"]))
      else
        @unsupported_lines += 1
      end
    rescue JSON::ParserError
      @corrupt_lines += 1
    end

    def finish!
      return self if @finished
      @finished = true
      @lanes.each_value do |ln|
        while !ln.stack.empty?
          finish_top(ln, ln.last_t, 0, "incomplete")
        end
      end
      @requests = @request_ring.to_a
      @standalone = @standalone_ring.to_a
      @dropped_requests = @request_ring.dropped
      self
    end

    def incomplete_count
      finish! unless @finished
      @requests.count(&:incomplete?) + @standalone.count(&:incomplete?)
    end

    def total_dropped
      finish! unless @finished
      @dropped_events + @dropped_requests + @dropped_spans + @dropped_routes + @dropped_statements
    end

    def diagnostics(n_plus_one_threshold: DEFAULT_N_PLUS_ONE_THRESHOLD,
                    repeated_write_threshold: DEFAULT_REPEATED_WRITE_THRESHOLD,
                    slow_query_us: DEFAULT_SLOW_QUERY_US,
                    min_samples: DEFAULT_MIN_SAMPLES,
                    suppress: nil,
                    max_groups: DEFAULT_MAX_DIAGNOSTIC_GROUPS,
                    max_warnings: DEFAULT_MAX_DIAGNOSTIC_WARNINGS)
      finish! unless @finished
      Diagnostics.analyze(
        @requests,
        n_plus_one_threshold: n_plus_one_threshold,
        repeated_write_threshold: repeated_write_threshold,
        slow_query_us: slow_query_us,
        min_samples: min_samples,
        suppress: suppress,
        max_groups: max_groups,
        max_warnings: max_warnings
      )
    end

    def to_h
      finish! unless @finished
      {
        "report_version" => REPORT_VERSION,
        "event_schema" => SCHEMA,
        "summary" => {
          "request_count" => @requests.length,
          "standalone_count" => @standalone.length,
          "incomplete_count" => incomplete_count,
          "event_count" => @event_count,
          "orphans" => @orphans,
          "corrupt_lines" => @corrupt_lines,
          "unsupported_lines" => @unsupported_lines,
          "dropped" => {
            "events" => @dropped_events,
            "requests" => @dropped_requests,
            "spans" => @dropped_spans,
            "routes" => @dropped_routes,
            "statements" => @dropped_statements
          }
        },
        "requests" => @requests.map { |r| request_to_h(r) },
        "standalone" => @standalone.map { |s| standalone_to_h(s) }
      }
    end

    def to_json(pretty: false)
      pretty ? JSON.pretty_generate(to_h) : JSON.generate(to_h)
    end

    def to_text
      finish! unless @finished
      lines = []
      @requests.each { |r| lines << r.to_line(@dropped_events) }
      @standalone.each { |s| lines << s.to_line(@dropped_events) }
      total_dropped = @dropped_events + @dropped_requests + @dropped_spans + @dropped_routes + @dropped_statements
      summary = "[spin-profiler] summary: requests=#{@requests.length} standalone=#{@standalone.length} " \
                "incomplete=#{incomplete_count} events=#{@event_count} orphans=#{@orphans} dropped=#{total_dropped}"
      summary += " corrupt=#{@corrupt_lines}" if @corrupt_lines > 0
      lines << summary
      lines.join("\n") + "\n"
    end

    private

    def lane_for(run, pid, lane_id)
      key = [run, pid, lane_id]
      @lanes[key] ||= LaneState.new(run, pid, lane_id)
    end

    def report_outcome(val)
      return "incomplete" if val == "incomplete"
      Sanitize.outcome_ok(val)
    end

    def open_span(ln, kind, span, parent, t, method, route, name, operation, statement, cache, depth, source)
      if kind != "request"
        cur_req = ln.requests.last
        if cur_req
          if cur_req.spans_recorded >= @max_spans_per_request
            @dropped_spans += 1
            cur_req.dropped_spans += 1
            cur_req.incomplete = true
            ln.stack << Open.new(span, kind, t, method, route, name, operation, statement, cache, depth, source, true)
            return
          end
          cur_req.spans_recorded += 1
        elsif ln.standalone
          if ln.standalone.spans_recorded >= @max_spans_per_request
            @dropped_spans += 1
            ln.standalone.dropped_spans += 1
            ln.standalone.incomplete = true
            ln.stack << Open.new(span, kind, t, method, route, name, operation, statement, cache, depth, source, true)
            return
          end
          ln.standalone.spans_recorded += 1
        end
      end

      ln.stack << Open.new(span, kind, t, method, route, name, operation, statement, cache, depth, source, false)
      if kind == "request"
        ln.requests << ActiveRequest.new(span, parent, ln.lane_id, method, route, t)
      elsif kind == "transaction" && ln.requests.empty? && ln.standalone.nil?
        ln.standalone = ActiveStandalone.new(span, ln.lane_id, kind, operation, statement, source, t)
      end
    end

    def close_span(ln, kind, span, t, status, outcome, rows = -1)
      i = ln.stack.length - 1
      # Prefer exact span match when span id is present, otherwise nearest matching kind.
      if span > 0
        while i >= 0 && !(ln.stack[i].kind == kind && ln.stack[i].span == span)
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
      # Overlapping sibling queries (leaf spans) can finish out of LIFO order without abandoning siblings.
      if kind == "query" && span > 0 && i < ln.stack.length - 1 &&
         ln.stack[(i + 1)..].all? { |f| f.kind == "query" }
        o = ln.stack.delete_at(i)
        finish_frame(ln, o, t, status, outcome, rows)
        return true
      end
      abandoned = ln.stack.length - 1 - i
      abandoned.times { finish_top(ln, t, 0, "incomplete") }
      finish_top(ln, t, status, outcome, rows)
      true
    end

    def finish_top(ln, t, status, outcome, rows = -1)
      o = ln.stack.pop
      finish_frame(ln, o, t, status, outcome, rows)
    end

    def finish_frame(ln, o, t, status, outcome, rows = -1)
      return if o.dropped
      parent_frame = ln.stack.last
      dur = t > o.t ? t - o.t : 0
      parent_frame.add_child_interval(o.t, t) unless parent_frame.nil?

      if o.kind == "request"
        req = ln.requests.pop
        if req
          @request_ring.push(req.finalize(ln.run, ln.pid, status, outcome, t))
        end
      else
        cur_req = ln.requests.last
        if cur_req
          cur_req.incomplete = true if outcome == "incomplete"
          if o.kind == "phase"
            child_us = IntervalUnion.length(o.child_intervals, o.t, t)
            self_us = dur > child_us ? dur - child_us : 0
            cur_req.add_phase(o.name, o.t, t, self_us)
          elsif o.kind == "query"
            cur_req.add_query(o.statement, o.t, t, o.operation, o.source, outcome, rows)
          elsif o.kind == "transaction"
            cur_req.add_transaction
          end
        elsif ln.standalone
          st = ln.standalone
          st.incomplete = true if outcome == "incomplete"
          if o.kind == "query"
            st.add_query(o.statement, o.t, t)
          elsif o.kind == "transaction"
            st.add_transaction
          end
          if o.span == st.span
            @standalone_ring.push(st.finalize(ln.run, ln.pid, outcome, t))
            ln.standalone = nil
          end
        elsif o.kind == "query"
          @standalone_ring.push(
            StandaloneReport.new(
              ln.run, ln.pid, ln.lane_id, o.span, "query", o.operation, o.statement, o.source,
              outcome, outcome == "incomplete", dur, 1, dur, dur, o.statement, dur, 0, 0
            )
          )
        end
      end
    end

    def request_to_h(r)
      {
        "run" => r.run,
        "pid" => r.pid,
        "lane" => r.lane,
        "span" => r.span,
        "parent" => r.parent,
        "method" => r.method,
        "route" => r.route,
        "status" => r.status,
        "outcome" => r.outcome,
        "incomplete" => r.incomplete?,
        "elapsed_us" => r.elapsed_us,
        "phases" => r.phases.map do |p|
          {
            "name" => p.name,
            "count" => p.count,
            "inclusive_us" => p.inclusive_us,
            "exclusive_us" => p.exclusive_us
          }
        end,
        "queries" => {
          "count" => r.query_count,
          "duration_us" => r.query_duration_us,
          "inclusive_us" => r.query_inclusive_us,
          "slowest_id" => r.slowest_query_id >= 0 ? r.slowest_query_id : nil,
          "slowest_us" => r.slowest_query_us >= 0 ? r.slowest_query_us : nil
        },
        "transactions" => {
          "count" => r.transaction_count
        },
        "dropped_spans" => r.dropped_spans
      }
    end

    def standalone_to_h(s)
      h = {
        "run" => s.run,
        "pid" => s.pid,
        "lane" => s.lane,
        "span" => s.span,
        "kind" => s.kind
      }
      h["operation"] = s.operation unless s.operation.empty?
      h["statement"] = s.statement if s.statement >= 0
      h["source"] = s.source unless s.source.empty?
      h["outcome"] = s.outcome
      h["incomplete"] = s.incomplete?
      h["elapsed_us"] = s.elapsed_us
      h["queries"] = {
        "count" => s.query_count,
        "duration_us" => s.query_duration_us,
        "inclusive_us" => s.query_inclusive_us,
        "slowest_id" => s.slowest_query_id >= 0 ? s.slowest_query_id : nil,
        "slowest_us" => s.slowest_query_us >= 0 ? s.slowest_query_us : nil
      }
      h["transactions"] = { "count" => s.transaction_count }
      h["dropped_spans"] = s.dropped_spans
      h
    end
  end
end
