# Portable diagnostics engine for slow queries, possible N+1 loops, and repeated writes.
# Works on both CRuby and native Spinel with zero dependencies.
module SpinProfiler
  CHECK_VERSION = 1

  TX_CONTROL_OPS = ["begin", "commit", "rollback", "savepoint"]
  READ_OPS = ["select"]
  WRITE_OPS = ["insert", "update", "delete"]

  DEFAULT_N_PLUS_ONE_THRESHOLD = 3
  DEFAULT_REPEATED_WRITE_THRESHOLD = 3
  DEFAULT_SLOW_QUERY_US = 50_000
  DEFAULT_MIN_SAMPLES = 1
  DEFAULT_MAX_DIAGNOSTIC_GROUPS = 256
  DEFAULT_MAX_DIAGNOSTIC_WARNINGS = 256

  # One completed query observation attached to a request or assertion scope.
  class QuerySample
    attr_reader :statement, :operation, :source, :dur, :outcome, :rows

    def initialize(statement, operation, source, dur, outcome, rows = -1)
      @statement = statement
      @operation = operation
      @source = source
      @dur = dur < 0 ? 0 : dur
      @outcome = outcome
      @rows = rows
    end

    def tx_control?
      TX_CONTROL_OPS.include?(@operation)
    end

    def read?
      READ_OPS.include?(@operation)
    end

    def write?
      WRITE_OPS.include?(@operation)
    end

    def failed?
      @outcome != "ok"
    end
  end

  # One per-request diagnostic finding (never contains SQL text or bind values).
  class Diagnostic
    attr_reader :kind, :route, :method, :request_span, :statement, :operation, :source,
                :count, :failed_count, :total_us, :max_us, :threshold, :advice

    def initialize(kind, route, method, request_span, statement, operation, source,
                   count, failed_count, total_us, max_us, threshold, advice)
      @kind = kind
      @route = route
      @method = method
      @request_span = request_span
      @statement = statement
      @operation = operation
      @source = source
      @count = count
      @failed_count = failed_count
      @total_us = total_us
      @max_us = max_us
      @threshold = threshold
      @advice = advice
    end

    def advisory?
      @kind == "slow_query" || @kind == "repeated_write"
    end

    def to_line
      stmt_label = @statement > 0 ? "##{@statement}" : "unknown"
      fail_part = @failed_count > 0 ? " failed=#{@failed_count}" : ""
      thresh_unit = @kind == "slow_query" ? "#{@threshold}us" : @threshold.to_s
      "[spin-profiler] #{@kind} #{@method} #{@route} stmt=#{stmt_label} op=#{@operation} " \
      "source=#{@source} count=#{@count}#{fail_part} total=#{@total_us}us max=#{@max_us}us " \
      "threshold=#{thresh_unit} | #{@advice}"
    end

    def to_h
      {
        "kind" => @kind,
        "route" => @route,
        "method" => @method,
        "request_span" => @request_span,
        # The reader keeps Spinel from tracing diagnostic fields as JSON callbacks.
        "statement" => statement > 0 ? statement : nil,
        "operation" => @operation,
        "source" => @source,
        "count" => @count,
        "failed_count" => @failed_count,
        "total_us" => @total_us,
        "max_us" => @max_us,
        "threshold" => @threshold,
        "advice" => @advice
      }
    end

    def to_json
      stmt_json = @statement > 0 ? @statement.to_s : "null"
      s = "{\"kind\":\"#{@kind}\",\"route\":\"#{@route}\",\"method\":\"#{@method}\""
      s += ",\"request_span\":#{@request_span},\"statement\":#{stmt_json},\"operation\":\"#{@operation}\""
      s += ",\"source\":\"#{@source}\",\"count\":#{@count},\"failed_count\":#{@failed_count}"
      s += ",\"total_us\":#{@total_us},\"max_us\":#{@max_us},\"threshold\":#{@threshold}"
      s += ",\"advice\":\"#{@advice}\"}"
      s
    end
  end

  # Internal per-group accumulator (monomorphic for Spinel).
  class QueryGroup
    attr_reader :statement, :source, :operation
    attr_accessor :count, :failed_count, :total_us, :max_us,
                  :slow_count, :slow_failed_count, :slow_total_us, :slow_max_us

    def initialize(statement, source, operation)
      @statement = statement
      @source = source
      @operation = operation
      @count = 0
      @failed_count = 0
      @total_us = 0
      @max_us = 0
      @slow_count = 0
      @slow_failed_count = 0
      @slow_total_us = 0
      @slow_max_us = 0
    end
  end

  # Result of analyzing a list of RequestReports.
  class DiagnosticsResult
    attr_reader :diagnostics, :dropped_groups, :dropped_warnings, :suppressed_count,
                :transaction_control_count, :analyzed_requests

    def initialize(diagnostics, dropped_groups, dropped_warnings, suppressed_count,
                   transaction_control_count, analyzed_requests)
      @diagnostics = diagnostics
      @dropped_groups = dropped_groups
      @dropped_warnings = dropped_warnings
      @suppressed_count = suppressed_count
      @transaction_control_count = transaction_control_count
      @analyzed_requests = analyzed_requests
    end

    def n_plus_one
      out = []
      i = 0
      while i < @diagnostics.length
        d = @diagnostics[i]
        out << d if d.kind == "possible_n_plus_one"
        i += 1
      end
      out
    end

    def slow_queries
      out = []
      i = 0
      while i < @diagnostics.length
        d = @diagnostics[i]
        out << d if d.kind == "slow_query"
        i += 1
      end
      out
    end

    def repeated_writes
      out = []
      i = 0
      while i < @diagnostics.length
        d = @diagnostics[i]
        out << d if d.kind == "repeated_write"
        i += 1
      end
      out
    end

    def empty? = @diagnostics.empty?

    def to_text
      lines = []
      i = 0
      while i < @diagnostics.length
        lines << @diagnostics[i].to_line
        i += 1
      end
      lines << "[spin-profiler] diagnostics: total=#{@diagnostics.length} " \
               "n_plus_one=#{n_plus_one.length} slow_queries=#{slow_queries.length} " \
               "repeated_writes=#{repeated_writes.length} suppressed=#{@suppressed_count} " \
               "dropped_groups=#{@dropped_groups} dropped_warnings=#{@dropped_warnings}"
      lines.join("\n") + "\n"
    end
  end

  # Analyzes RequestReport objects per request without cross-request grouping.
  class Diagnostics
    ADVICE_N_PLUS_ONE = "Possible N+1 query: batch with WHERE id IN (...), JOIN, or eager loading."
    ADVICE_REPEATED_WRITE = "Repeated write in one request: batch writes or group inside one transaction."
    ADVICE_SLOW_QUERY = "Slow query: inspect indexes, query plan, and rows scanned."

    def self.analyze(requests,
                     n_plus_one_threshold: DEFAULT_N_PLUS_ONE_THRESHOLD,
                     repeated_write_threshold: DEFAULT_REPEATED_WRITE_THRESHOLD,
                     slow_query_us: DEFAULT_SLOW_QUERY_US,
                     min_samples: DEFAULT_MIN_SAMPLES,
                     suppress: nil,
                     max_groups: DEFAULT_MAX_DIAGNOSTIC_GROUPS,
                     max_warnings: DEFAULT_MAX_DIAGNOSTIC_WARNINGS)
      new(
        n_plus_one_threshold: n_plus_one_threshold,
        repeated_write_threshold: repeated_write_threshold,
        slow_query_us: slow_query_us,
        min_samples: min_samples,
        suppress: suppress,
        max_groups: max_groups,
        max_warnings: max_warnings
      ).analyze(requests)
    end

    def initialize(n_plus_one_threshold: DEFAULT_N_PLUS_ONE_THRESHOLD,
                   repeated_write_threshold: DEFAULT_REPEATED_WRITE_THRESHOLD,
                   slow_query_us: DEFAULT_SLOW_QUERY_US,
                   min_samples: DEFAULT_MIN_SAMPLES,
                   suppress: nil,
                   max_groups: DEFAULT_MAX_DIAGNOSTIC_GROUPS,
                   max_warnings: DEFAULT_MAX_DIAGNOSTIC_WARNINGS)
      @n_plus_one_threshold = Sanitize.int_or(n_plus_one_threshold, DEFAULT_N_PLUS_ONE_THRESHOLD)
      @repeated_write_threshold = Sanitize.int_or(repeated_write_threshold, DEFAULT_REPEATED_WRITE_THRESHOLD)
      @slow_query_us = Sanitize.int_or(slow_query_us, DEFAULT_SLOW_QUERY_US)
      @min_samples = Sanitize.int_or(min_samples, DEFAULT_MIN_SAMPLES)
      @min_samples = 1 if @min_samples < 1
      @suppress = suppress.nil? ? [] : suppress
      @max_groups = Sanitize.int_or(max_groups, DEFAULT_MAX_DIAGNOSTIC_GROUPS)
      @max_groups = 1 if @max_groups < 1
      @max_warnings = Sanitize.int_or(max_warnings, DEFAULT_MAX_DIAGNOSTIC_WARNINGS)
      @max_warnings = 0 if @max_warnings < 0
    end

    def analyze(requests)
      candidates = []
      dropped_groups = 0
      tx_controls = 0
      suppressed_count = 0

      ri = 0
      while ri < requests.length
        req = requests[ri]
        res = analyze_request(req, candidates)
        dropped_groups += res[0]
        tx_controls += res[1]
        ri += 1
      end

      # Apply min_samples filter across distinct requests sharing (kind, route, statement, source).
      if @min_samples > 1
        counts = {}
        i = 0
        while i < candidates.length
          d = candidates[i]
          k = "#{d.kind}|#{d.route}|#{d.statement}|#{d.source}"
          counts[k] = (counts[k] || 0) + 1
          i += 1
        end
        filtered = []
        j = 0
        while j < candidates.length
          d = candidates[j]
          k = "#{d.kind}|#{d.route}|#{d.statement}|#{d.source}"
          filtered << d if (counts[k] || 0) >= @min_samples
          j += 1
        end
        candidates = filtered
      end

      # Apply suppression rules and max_warnings cap.
      emitted = []
      dropped_warnings = 0
      k = 0
      while k < candidates.length
        d = candidates[k]
        if suppressed?(d)
          suppressed_count += 1
        elsif emitted.length < @max_warnings
          emitted << d
        else
          dropped_warnings += 1
        end
        k += 1
      end

      DiagnosticsResult.new(emitted, dropped_groups, dropped_warnings, suppressed_count, tx_controls, requests.length)
    end

    private

    def analyze_request(req, out)
      samples = req.query_samples
      return [0, 0] if samples.nil? || samples.empty?

      route = Sanitize.route_ok(req.route)
      method = Sanitize.method_ok(req.method)
      span = req.span

      read_order = []
      read_groups = {}
      write_order = []
      write_groups = {}
      slow_order = []
      slow_groups = {}
      total_groups = 0
      dropped_groups = 0
      tx_controls = 0

      i = 0
      while i < samples.length
        s = samples[i]
        op = Sanitize.operation_ok(s.operation)
        if TX_CONTROL_OPS.include?(op)
          tx_controls += 1
          i += 1
          next
        end

        stmt = s.statement > 0 ? s.statement : -1
        clean_src = s.source.empty? ? "" : Sanitize.source_ok(s.source)
        src = clean_src.empty? ? "unavailable" : clean_src
        failed = s.outcome != "ok"
        dur = s.dur

        if READ_OPS.include?(op) && stmt > 0
          key = "#{stmt}|#{src}"
          grp = read_groups[key]
          if grp.nil?
            if total_groups >= @max_groups
              dropped_groups += 1
            else
              grp = QueryGroup.new(stmt, src, op)
              read_groups[key] = grp
              read_order << key
              total_groups += 1
            end
          end
          if grp
            grp.count += 1
            grp.failed_count += 1 if failed
            grp.total_us += dur
            grp.max_us = dur if dur > grp.max_us
          end
        elsif WRITE_OPS.include?(op) && stmt > 0
          key = "#{stmt}|#{src}|#{op}"
          grp = write_groups[key]
          if grp.nil?
            if total_groups >= @max_groups
              dropped_groups += 1
            else
              grp = QueryGroup.new(stmt, src, op)
              write_groups[key] = grp
              write_order << key
              total_groups += 1
            end
          end
          if grp
            grp.count += 1
            grp.failed_count += 1 if failed
            grp.total_us += dur
            grp.max_us = dur if dur > grp.max_us
          end
        end

        if @slow_query_us > 0 && dur >= @slow_query_us
          skey = "#{stmt}|#{src}|#{op}"
          sgrp = slow_groups[skey]
          if sgrp.nil?
            if total_groups >= @max_groups
              dropped_groups += 1
            else
              sgrp = QueryGroup.new(stmt, src, op)
              slow_groups[skey] = sgrp
              slow_order << skey
              total_groups += 1
            end
          end
          if sgrp
            sgrp.slow_count += 1
            sgrp.slow_failed_count += 1 if failed
            sgrp.slow_total_us += dur
            sgrp.slow_max_us = dur if dur > sgrp.slow_max_us
          end
        end

        i += 1
      end

      if @n_plus_one_threshold > 0
        ri = 0
        while ri < read_order.length
          g = read_groups[read_order[ri]]
          if g.count >= @n_plus_one_threshold
            out << Diagnostic.new(
              "possible_n_plus_one", route, method, span, g.statement, g.operation, g.source,
              g.count, g.failed_count, g.total_us, g.max_us, @n_plus_one_threshold, ADVICE_N_PLUS_ONE
            )
          end
          ri += 1
        end
      end

      if @repeated_write_threshold > 0
        wi = 0
        while wi < write_order.length
          g = write_groups[write_order[wi]]
          if g.count >= @repeated_write_threshold
            out << Diagnostic.new(
              "repeated_write", route, method, span, g.statement, g.operation, g.source,
              g.count, g.failed_count, g.total_us, g.max_us, @repeated_write_threshold, ADVICE_REPEATED_WRITE
            )
          end
          wi += 1
        end
      end

      if @slow_query_us > 0
        si = 0
        while si < slow_order.length
          g = slow_groups[slow_order[si]]
          if g.slow_count > 0
            out << Diagnostic.new(
              "slow_query", route, method, span, g.statement, g.operation, g.source,
              g.slow_count, g.slow_failed_count, g.slow_total_us, g.slow_max_us, @slow_query_us, ADVICE_SLOW_QUERY
            )
          end
          si += 1
        end
      end

      [dropped_groups, tx_controls]
    end

    def suppressed?(diag)
      return false if @suppress.empty?
      i = 0
      while i < @suppress.length
        rule = @suppress[i]
        if rule.is_a?(String)
          return true if match_string_rule?(rule, diag)
        end
        i += 1
      end
      false
    end

    def match_string_rule?(rule, diag)
      if rule.start_with?("statement:")
        val = rule[10, rule.length - 10]
        return diag.statement > 0 && diag.statement.to_s == val
      elsif rule.start_with?("route:")
        return diag.route == rule[6, rule.length - 6]
      elsif rule.start_with?("source:")
        return diag.source == rule[7, rule.length - 7]
      elsif rule.start_with?("kind:")
        return diag.kind == rule[5, rule.length - 5]
      elsif rule.start_with?("operation:")
        return diag.operation == rule[10, rule.length - 10]
      end
      false
    end
  end
end
