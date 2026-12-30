# frozen_string_literal: true

# Contract v1: see docs/events.md. No dependencies, no metaprogramming.
require_relative "spin_profiler/capture_writer"
require_relative "spin_profiler/diagnostics"
require_relative "spin_profiler/assertions"

module SpinProfiler
  SOURCE_STACK = []
  LIB_PREFIX = RUBY_ENGINE == "spinel" ? "" : (File.expand_path("spin_profiler", __dir__) + "/")
  LIB_FILE = RUBY_ENGINE == "spinel" ? "" : File.expand_path(__FILE__)

  # Explicit source label scope (works on both CRuby and native Spinel).
  def self.with_source(label)
    cleaned = Sanitize.source_ok(label)
    if RUBY_ENGINE == "spinel"
      SOURCE_STACK << cleaned
      begin
        yield
      ensure
        SOURCE_STACK.pop
      end
    else
      stack = (Thread.current[:__spin_profiler_sources] ||= [])
      stack << cleaned
      begin
        yield
      ensure
        stack.pop
        Thread.current[:__spin_profiler_sources] = nil if stack.empty?
      end
    end
  end

  def self.current_source_label
    if RUBY_ENGINE == "spinel"
      SOURCE_STACK.empty? ? "" : SOURCE_STACK.last
    else
      stack = Thread.current[:__spin_profiler_sources]
      stack.nil? || stack.empty? ? "" : stack.last
    end
  end

  # Opt-in CRuby application frame attribution (never returns absolute paths or arguments).
  def self.capture_app_source(app_root)
    return "" if RUBY_ENGINE == "spinel"

    root = app_root.nil? || app_root.empty? ? Dir.pwd : app_root
    prefix = root.end_with?("/") ? root : root + "/"
    locs = caller_locations(2, 40)
    return "" if locs.nil?

    i = 0
    while i < locs.length
      loc = locs[i]
      path = loc.absolute_path || loc.path
      if path && path.start_with?(prefix) &&
         path != LIB_FILE && !path.start_with?(LIB_PREFIX) &&
         !path.include?("/lib/spinoff") && !path.include?("/lib/road") &&
         !path.include?("/gems/")
        rel = path[prefix.length, path.length - prefix.length]
        cleaned = Sanitize.source_ok("#{rel}:#{loc.lineno}")
        return cleaned unless cleaned.empty?
      end
      i += 1
    end
    ""
  rescue StandardError
    ""
  end
  VERSION = "0.4.1"
  SCHEMA = 1
  REPORT_VERSION = 1

  METHODS = %w[GET HEAD POST PUT PATCH DELETE OPTIONS]
  OPERATIONS = %w[select insert update delete begin commit rollback savepoint ddl pragma]
  CACHES = %w[hit miss temporary]
  OUTCOMES = %w[ok error rollback halted]

  DEFAULT_CAPACITY = 10_000
  DEFAULT_MAX_REQUESTS = 200
  DEFAULT_MAX_SPANS_PER_REQUEST = 500
  DEFAULT_MAX_ROUTES = 200
  DEFAULT_MAX_STATEMENTS = 500
  DEFAULT_MAX_EXPORT_BYTES = 1_048_576
  DEFAULT_MAX_STACK_DEPTH = 128
  DEFAULT_MAX_LANES = 256

  TOKEN_PREFIXES = ["sk_", "pk_", "ghp_", "gho_", "glpat-", "xoxb-", "xoxp-", "AKIA", "eyJ"]

  # Microsecond monotonic clock. Tests subclass it.
  class Clock
    def now_us = (Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1_000_000).to_i
  end

  # Inclusive [start_t, end_t] microsecond interval.
  class Interval
    attr_reader :start_t, :end_t

    def initialize(start_t, end_t)
      @start_t = start_t
      @end_t = end_t < start_t ? start_t : end_t
    end
  end

  # Exact interval union length (in microseconds) clamped to [min_t, max_t].
  module IntervalUnion
    def self.length(intervals, min_t, max_t)
      return 0 if intervals.nil? || intervals.empty? || max_t <= min_t

      clamped = []
      i = 0
      while i < intervals.length
        iv = intervals[i]
        s = iv.start_t < min_t ? min_t : iv.start_t
        e = iv.end_t > max_t ? max_t : iv.end_t
        clamped << Interval.new(s, e) if e > s
        i += 1
      end
      return 0 if clamped.empty?
      return clamped[0].end_t - clamped[0].start_t if clamped.length == 1

      clamped.sort! { |a, b| a.start_t == b.start_t ? a.end_t <=> b.end_t : a.start_t <=> b.start_t }
      total = 0
      cur_s = clamped[0].start_t
      cur_e = clamped[0].end_t
      j = 1
      while j < clamped.length
        iv = clamped[j]
        if iv.start_t <= cur_e
          cur_e = iv.end_t if iv.end_t > cur_e
        else
          total += cur_e - cur_s
          cur_s = iv.start_t
          cur_e = iv.end_t
        end
        j += 1
      end
      total + (cur_e - cur_s)
    end
  end

  # Strict allowlist and secret-redaction helpers shared by live Sink and offline Report.
  module Sanitize
    def self.clean(text, max_len = 128)
      return "" if text.nil?

      s = text.is_a?(String) ? text : ""
      out = ""
      s.each_char do |ch|
        b = ch.ord
        break if out.length >= max_len

        out += ch if b >= 32 && b < 127 && ch != "\"" && ch != "\\"
      end
      out
    end

    def self.ident(text, max_len = 64, fallback = "other")
      return fallback if text.nil? || !text.is_a?(String) || text.empty?

      out = ""
      text.each_char do |ch|
        b = ch.ord
        ok = (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) ||
             ch == "_" || ch == "-" || ch == "." || ch == ":"
        return fallback unless ok

        out += ch
        return fallback if out.length > max_len
      end
      out.empty? ? fallback : out
    end

    def self.run_id(text) = ident(text, 64, "run")

    def self.hello_name(host, capabilities)
      h = ident(host, 32, "unknown")
      return h if capabilities.nil? || !capabilities.is_a?(String) || capabilities.empty?

      caps = []
      capabilities.split(",").each do |part|
        cleaned = ident(part, 32, "")
        caps << cleaned unless cleaned.empty?
      end
      clean(h + ":" + caps.join(","), 128)
    end

    def self.method_ok(method) = method.is_a?(String) && METHODS.include?(method) ? method : "OTHER"

    def self.operation_ok(operation) = operation.is_a?(String) && OPERATIONS.include?(operation) ? operation : "other"

    def self.cache_ok(cache) = cache.is_a?(String) && CACHES.include?(cache) ? cache : "unknown"

    def self.outcome_ok(outcome) = outcome.is_a?(String) && OUTCOMES.include?(outcome) ? outcome : "unknown"

    # Route templates never carry query strings, fragments, whitespace, URLs with
    # schemes, credentials, emails, key=value pairs, or opaque secret tokens.
    def self.route_ok(text)
      return "(unmatched)" if text.nil? || !text.is_a?(String) || text.empty?
      return text if text == "(unmatched)" || text == "(other)" || text == "(redacted)"

      i = 0
      while i < text.length
        ch = text[i]
        b = ch.ord
        break if ch == "?" || ch == "#" || ch == ";" || b <= 32

        i += 1
      end
      trimmed = clean(text[0, i], 128)
      return "(unmatched)" if trimmed.empty?
      return "(redacted)" if trimmed.include?("://")

      parts = trimmed.split("/", -1)
      out = []
      j = 0
      while j < parts.length
        seg = parts[j]
        out << if seg.empty?
                 ""
               elsif sensitive_segment?(seg)
                 ":redacted"
               else
                 seg
               end
        j += 1
      end
      out.join("/")
    end

    def self.sensitive_segment?(seg)
      return true if seg.include?("@") || seg.include?("=")
      # Allow route params like ":id", reject "user:pass"
      return true if seg.include?(":") && !seg.start_with?(":")

      k = 0
      while k < TOKEN_PREFIXES.length
        return true if seg.start_with?(TOKEN_PREFIXES[k])

        k += 1
      end
      # Long opaque token without param prefix (e.g. hex/base64 secret >= 32 chars)
      if seg.length >= 32 && !seg.start_with?(":") && !seg.start_with?("*")
        has_digit = false
        has_upper = false
        has_lower = false
        seg.each_char do |ch|
          b = ch.ord
          has_digit = true if b >= 48 && b <= 57
          has_upper = true if b >= 65 && b <= 90
          has_lower = true if b >= 97 && b <= 122
        end
        return true if has_digit && (has_upper || has_lower) && !seg.include?("-")
      end
      false
    end

    # Project-relative "file:line" only: no absolute path, traversal, schemes, or query chars.
    def self.source_ok(text)
      return "" if text.nil? || !text.is_a?(String) || text.empty?
      return "" if text.start_with?("/", "~") ||
                   text.include?("..") || text.include?(":\\") || text.include?("://")

      out = ""
      text.each_char do |ch|
        b = ch.ord
        ok = (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) ||
             ch == "_" || ch == "-" || ch == "." || ch == "/" || ch == ":"
        return "" unless ok

        out += ch
        break if out.length >= 128
      end
      out
    end

    def self.int_or(val, fallback) = val.is_a?(Integer) ? val : fallback
  end

  # One normalized record. "" and -1 mean absent or unknown.
  class Event
    attr_accessor :dur
    attr_reader :kind, :lane, :span, :parent, :t, :method, :route, :name, :status, :operation, :statement, :rows, :cache, :depth, :source, :outcome

    def initialize(kind, lane, span, parent, t)
      @kind = kind
      @lane = lane
      @span = span
      @parent = parent
      @t = t
      @dur = -1
      @method = ""
      @route = ""
      @name = ""
      @status = 0
      @operation = ""
      @statement = -1
      @rows = -1
      @cache = ""
      @depth = 0
      @source = ""
      @outcome = ""
    end

    def fill(method, route, name, status, operation, statement, rows, cache, depth, source, outcome)
      @method = method
      @route = route
      @name = name
      @status = status
      @operation = operation
      @statement = statement
      @rows = rows
      @cache = cache
      @depth = depth
      @source = source
      @outcome = outcome
      self
    end

    # One JSON object, fixed key order; absent fields are left out.
    def to_json(run, pid)
      s = "{\"v\":#{SCHEMA},\"kind\":\"#{@kind}\",\"run\":\"#{run}\",\"pid\":#{pid},\"lane\":#{@lane}"
      s += ",\"span\":#{@span},\"parent\":#{@parent},\"t\":#{@t}"
      s += ",\"dur\":#{@dur}" if @dur >= 0
      s += ",\"method\":\"#{@method}\"" unless @method.empty?
      s += ",\"route\":\"#{@route}\"" unless @route.empty?
      s += ",\"name\":\"#{@name}\"" unless @name.empty?
      s += ",\"status\":#{@status}" if @status > 0
      s += ",\"operation\":\"#{@operation}\"" unless @operation.empty?
      s += ",\"statement\":#{@statement}" if @statement >= 0
      s += ",\"rows\":#{@rows}" if @rows >= 0
      s += ",\"cache\":\"#{@cache}\"" unless @cache.empty?
      s += ",\"depth\":#{@depth}" if @depth > 0
      s += ",\"source\":\"#{@source}\"" unless @source.empty?
      s += ",\"outcome\":\"#{@outcome}\"" unless @outcome.empty?
      s + "}"
    end
  end

  # O(1) bounded circular index ring buffer for Event objects (monomorphic for Spinel).
  class EventRing
    attr_reader :capacity, :dropped

    def initialize(capacity)
      @capacity = capacity < 0 ? 0 : capacity
      @buf = []
      @head = 0
      @dropped = 0
    end

    def push(item)
      if @capacity == 0
        @dropped += 1
        return true
      end
      if @buf.length < @capacity
        @buf << item
        false
      else
        @buf[@head] = item
        @head += 1
        @head = 0 if @head >= @capacity
        @dropped += 1
        true
      end
    end

    def length = @buf.length
    def empty? = @buf.empty?

    def to_a
      n = @buf.length
      return [] if n == 0
      return @buf.dup if @head == 0

      out = []
      i = @head
      while i < n
        out << @buf[i]
        i += 1
      end
      i = 0
      while i < @head
        out << @buf[i]
        i += 1
      end
      out
    end

    def clear
      @buf = []
      @head = 0
      @dropped = 0
      self
    end
  end

  # Aggregated stat for one observed phase inside a request.
  class PhaseStat
    attr_reader :name, :count, :inclusive_us, :exclusive_us

    def initialize(name, count, inclusive_us, exclusive_us)
      @name = name
      @count = count
      @inclusive_us = inclusive_us
      @exclusive_us = exclusive_us
    end

    def to_json(*_args) = "{\"name\":\"#{@name}\",\"count\":#{@count},\"inclusive_us\":#{@inclusive_us},\"exclusive_us\":#{@exclusive_us}}"
  end

  # Completed (or incomplete) request summary.
  class RequestReport
    attr_reader :run, :pid, :lane, :span, :parent, :method, :route, :status, :outcome,
      :incomplete, :elapsed_us, :phases, :query_count, :query_duration_us,
      :query_inclusive_us, :slowest_query_id, :slowest_query_us,
      :transaction_count, :dropped_spans, :query_samples

    def initialize(run, pid, lane, span, parent, method, route, status, outcome, incomplete,
                   elapsed_us, phases, query_count, query_duration_us, query_inclusive_us,
                   slowest_query_id, slowest_query_us, transaction_count, dropped_spans,
                   query_samples = nil)
      @run = run
      @pid = pid
      @lane = lane
      @span = span
      @parent = parent
      @method = method
      @route = route
      @status = status
      @outcome = outcome
      @incomplete = incomplete
      @elapsed_us = elapsed_us
      @phases = phases
      @query_count = query_count
      @query_duration_us = query_duration_us
      @query_inclusive_us = query_inclusive_us
      @slowest_query_id = slowest_query_id
      @slowest_query_us = slowest_query_us
      @transaction_count = transaction_count
      @dropped_spans = dropped_spans
      @query_samples = query_samples.nil? ? [] : query_samples
    end

    def incomplete? = @incomplete

    def app_query_count = QuerySample.app_count(@query_samples)

    def to_line(dropped_events = 0)
      st = @status > 0 ? @status.to_s : "-"
      line = "[spin-profiler] #{@method} #{@route} #{st} #{@elapsed_us}us"
      unless @phases.empty?
        parts = []
        i = 0
        while i < @phases.length
          ph = @phases[i]
          parts << "#{ph.name}=#{ph.inclusive_us}us(excl #{ph.exclusive_us}us)"
          i += 1
        end
        line += " | phases: " + parts.join(", ")
      end
      if @query_count > 0
        slow = @slowest_query_id >= 0 ? ", slowest=##{@slowest_query_id} #{@slowest_query_us}us" : ", slowest=#{@slowest_query_us}us"
        line += " | queries: #{@query_count} (#{@query_duration_us}us#{slow})"
      else
        line += " | queries: 0 (0us)"
      end
      line += if @dropped_spans > 0 || dropped_events > 0
                " | dropped: spans=#{@dropped_spans} events=#{dropped_events}"
              else
                " | dropped: 0"
              end
      line += " [incomplete]" if @incomplete
      line
    end

    def to_json(*_args)
      phases_json = @phases.map(&:to_json).join(",")
      slow_id = @slowest_query_id >= 0 ? @slowest_query_id.to_s : "null"
      slow_us = @slowest_query_us >= 0 ? @slowest_query_us.to_s : "null"
      s = "{\"run\":\"#{@run}\",\"pid\":#{@pid},\"lane\":#{@lane},\"span\":#{@span},\"parent\":#{@parent}"
      s += ",\"method\":\"#{@method}\",\"route\":\"#{@route}\",\"status\":#{@status},\"outcome\":\"#{@outcome}\""
      s += ",\"incomplete\":#{@incomplete ? "true" : "false"},\"elapsed_us\":#{@elapsed_us}"
      s += ",\"phases\":[#{phases_json}]"
      s += ",\"queries\":{\"count\":#{@query_count},\"duration_us\":#{@query_duration_us}"
      s += ",\"inclusive_us\":#{@query_inclusive_us},\"slowest_id\":#{slow_id},\"slowest_us\":#{slow_us}}"
      s += ",\"transactions\":{\"count\":#{@transaction_count}}"
      s += ",\"dropped_spans\":#{@dropped_spans}}"
      s
    end
  end

  # Completed standalone root trace (query or transaction outside any request).
  class StandaloneReport
    attr_reader :run, :pid, :lane, :span, :kind, :operation, :statement, :source, :outcome,
      :incomplete, :elapsed_us, :query_count, :query_duration_us,
      :query_inclusive_us, :slowest_query_id, :slowest_query_us,
      :transaction_count, :dropped_spans

    def initialize(run, pid, lane, span, kind, operation, statement, source, outcome, incomplete,
                   elapsed_us, query_count, query_duration_us, query_inclusive_us,
                   slowest_query_id, slowest_query_us, transaction_count, dropped_spans)
      @run = run
      @pid = pid
      @lane = lane
      @span = span
      @kind = kind
      @operation = operation
      @statement = statement
      @source = source
      @outcome = outcome
      @incomplete = incomplete
      @elapsed_us = elapsed_us
      @query_count = query_count
      @query_duration_us = query_duration_us
      @query_inclusive_us = query_inclusive_us
      @slowest_query_id = slowest_query_id
      @slowest_query_us = slowest_query_us
      @transaction_count = transaction_count
      @dropped_spans = dropped_spans
    end

    def incomplete? = @incomplete

    def to_line(dropped_events = 0)
      label = @kind == "query" && @statement >= 0 ? "query ##{@statement}" : @kind
      line = "[spin-profiler] STANDALONE #{label} (#{@outcome}) #{@elapsed_us}us"
      if @query_count > 0
        slow = @slowest_query_id >= 0 ? ", slowest=##{@slowest_query_id} #{@slowest_query_us}us" : ", slowest=#{@slowest_query_us}us"
        line += " | queries: #{@query_count} (#{@query_duration_us}us#{slow})"
      else
        line += " | queries: 0 (0us)"
      end
      line += if @dropped_spans > 0 || dropped_events > 0
                " | dropped: spans=#{@dropped_spans} events=#{dropped_events}"
              else
                " | dropped: 0"
              end
      line += " [incomplete]" if @incomplete
      line
    end

    def to_json(*_args)
      slow_id = @slowest_query_id >= 0 ? @slowest_query_id.to_s : "null"
      slow_us = @slowest_query_us >= 0 ? @slowest_query_us.to_s : "null"
      stmt_json = @statement >= 0 ? @statement.to_s : "null"
      s = "{\"run\":\"#{@run}\",\"pid\":#{@pid},\"lane\":#{@lane},\"span\":#{@span},\"kind\":\"#{@kind}\""
      s += ",\"operation\":\"#{@operation}\"" unless @operation.empty?
      s += ",\"statement\":#{stmt_json}" if @statement >= 0
      s += ",\"source\":\"#{@source}\"" unless @source.empty?
      s += ",\"outcome\":\"#{@outcome}\",\"incomplete\":#{@incomplete ? "true" : "false"},\"elapsed_us\":#{@elapsed_us}"
      s += ",\"queries\":{\"count\":#{@query_count},\"duration_us\":#{@query_duration_us}"
      s += ",\"inclusive_us\":#{@query_inclusive_us},\"slowest_id\":#{slow_id},\"slowest_us\":#{slow_us}}"
      s += ",\"transactions\":{\"count\":#{@transaction_count}}"
      s += ",\"dropped_spans\":#{@dropped_spans}}"
      s
    end
  end

  # O(1) bounded ring for RequestReport.
  class RequestRing
    attr_reader :capacity, :dropped

    def initialize(capacity)
      @capacity = capacity < 0 ? 0 : capacity
      @buf = []
      @head = 0
      @dropped = 0
    end

    def push(item)
      if @capacity == 0
        @dropped += 1
        return true
      end
      if @buf.length < @capacity
        @buf << item
        false
      else
        @buf[@head] = item
        @head += 1
        @head = 0 if @head >= @capacity
        @dropped += 1
        true
      end
    end

    def length = @buf.length
    def empty? = @buf.empty?

    def last
      n = @buf.length
      return nil if n == 0
      return @buf[n - 1] if @head == 0

      idx = @head - 1
      idx = n - 1 if idx < 0
      @buf[idx]
    end

    def to_a
      n = @buf.length
      return [] if n == 0
      return @buf.dup if @head == 0

      out = []
      i = @head
      while i < n
        out << @buf[i]
        i += 1
      end
      i = 0
      while i < @head
        out << @buf[i]
        i += 1
      end
      out
    end

    def clear
      @buf = []
      @head = 0
      @dropped = 0
      self
    end
  end

  # O(1) bounded ring for StandaloneReport.
  class StandaloneRing
    attr_reader :capacity, :dropped

    def initialize(capacity)
      @capacity = capacity < 0 ? 0 : capacity
      @buf = []
      @head = 0
      @dropped = 0
    end

    def push(item)
      if @capacity == 0
        @dropped += 1
        return true
      end
      if @buf.length < @capacity
        @buf << item
        false
      else
        @buf[@head] = item
        @head += 1
        @head = 0 if @head >= @capacity
        @dropped += 1
        true
      end
    end

    def length = @buf.length
    def empty? = @buf.empty?

    def to_a
      n = @buf.length
      return [] if n == 0
      return @buf.dup if @head == 0

      out = []
      i = @head
      while i < n
        out << @buf[i]
        i += 1
      end
      i = 0
      while i < @head
        out << @buf[i]
        i += 1
      end
      out
    end

    def clear
      @buf = []
      @head = 0
      @dropped = 0
      self
    end
  end

  class PhaseRecord
    attr_reader :name, :start_t, :end_t, :self_us

    def initialize(name, start_t, end_t, self_us)
      @name = name
      @start_t = start_t
      @end_t = end_t
      @self_us = self_us
    end
  end

  class ActiveRequest
    attr_reader :span, :parent, :lane, :method, :route, :start_t, :phase_records,
      :query_count, :query_inclusive_us, :slowest_query_id, :slowest_query_us,
      :transaction_count, :query_samples
    attr_accessor :spans_recorded, :dropped_spans, :incomplete

    def initialize(span, parent, lane, method, route, start_t)
      @span = span
      @parent = parent
      @lane = lane
      @method = method
      @route = route
      @start_t = start_t
      @spans_recorded = 0
      @dropped_spans = 0
      @incomplete = false
      @phase_records = []
      @query_samples = []
      @query_count = 0
      @query_inclusive_us = 0
      @first_q_start = 0
      @first_q_end = 0
      @query_intervals = nil
      @slowest_query_id = -1
      @slowest_query_us = -1
      @transaction_count = 0
    end

    def add_phase(name, start_t, end_t, self_us) = @phase_records << PhaseRecord.new(name, start_t, end_t, self_us)

    def add_query(statement, start_t, end_t, operation = "other", source = "", outcome = "ok", rows = -1)
      dur = end_t > start_t ? end_t - start_t : 0
      @query_samples << QuerySample.new(statement, operation, source, dur, outcome, rows)
      if @query_count == 0
        @first_q_start = start_t
        @first_q_end = end_t
      elsif @query_count == 1
        @query_intervals = [Interval.new(@first_q_start, @first_q_end), Interval.new(start_t, end_t)]
      else
        @query_intervals << Interval.new(start_t, end_t)
      end
      @query_count += 1
      @query_inclusive_us += dur
      return unless @slowest_query_us < 0 || dur > @slowest_query_us

      @slowest_query_us = dur
      @slowest_query_id = statement
    end

    def add_transaction = @transaction_count += 1

    def finalize(run, pid, status, outcome, end_t)
      elapsed = end_t > @start_t ? end_t - @start_t : 0
      inc = @incomplete || outcome == "incomplete"
      q_dur = if @query_count == 0
                0
              elsif @query_count == 1
                s = @first_q_start < @start_t ? @start_t : @first_q_start
                e = @first_q_end > end_t ? end_t : @first_q_end
                e > s ? e - s : 0
              else
                IntervalUnion.length(@query_intervals, @start_t, end_t)
              end
      phases = build_phases(end_t)
      RequestReport.new(
        run, pid, @lane, @span, @parent, @method, @route, status, outcome, inc,
        elapsed, phases, @query_count, q_dur, @query_inclusive_us,
        @slowest_query_id, @slowest_query_us, @transaction_count, @dropped_spans,
        @query_samples
      )
    end

    private

    def build_phases(end_t)
      return [] if @phase_records.empty?

      order = []
      by_name = {}
      i = 0
      while i < @phase_records.length
        rec = @phase_records[i]
        bucket = by_name[rec.name]
        if bucket.nil?
          bucket = []
          by_name[rec.name] = bucket
          order << rec.name
        end
        bucket << rec
        i += 1
      end
      stats = []
      j = 0
      while j < order.length
        name = order[j]
        recs = by_name[name]
        intervals = []
        excl = 0
        k = 0
        while k < recs.length
          r = recs[k]
          intervals << Interval.new(r.start_t, r.end_t)
          excl += r.self_us
          k += 1
        end
        incl = IntervalUnion.length(intervals, @start_t, end_t)
        excl = incl if excl > incl
        stats << PhaseStat.new(name, recs.length, incl, excl)
        j += 1
      end
      stats
    end
  end

  class ActiveStandalone
    attr_reader :span, :lane, :kind, :operation, :statement, :source, :start_t
    attr_accessor :spans_recorded, :dropped_spans, :incomplete

    def initialize(span, lane, kind, operation, statement, source, start_t)
      @span = span
      @lane = lane
      @kind = kind
      @operation = operation
      @statement = statement
      @source = source
      @start_t = start_t
      @spans_recorded = 0
      @dropped_spans = 0
      @incomplete = false
      @query_count = 0
      @query_inclusive_us = 0
      @first_q_start = 0
      @first_q_end = 0
      @query_intervals = nil
      @slowest_query_id = -1
      @slowest_query_us = -1
      @transaction_count = 0
    end

    def add_query(statement, start_t, end_t)
      dur = end_t > start_t ? end_t - start_t : 0
      if @query_count == 0
        @first_q_start = start_t
        @first_q_end = end_t
      elsif @query_count == 1
        @query_intervals = [Interval.new(@first_q_start, @first_q_end), Interval.new(start_t, end_t)]
      else
        @query_intervals << Interval.new(start_t, end_t)
      end
      @query_count += 1
      @query_inclusive_us += dur
      return unless @slowest_query_us < 0 || dur > @slowest_query_us

      @slowest_query_us = dur
      @slowest_query_id = statement
    end

    def add_transaction = @transaction_count += 1

    def finalize(run, pid, outcome, end_t)
      elapsed = end_t > @start_t ? end_t - @start_t : 0
      inc = @incomplete || outcome == "incomplete"
      q_dur = if @query_count == 0
                0
              elsif @query_count == 1
                s = @first_q_start < @start_t ? @start_t : @first_q_start
                e = @first_q_end > end_t ? end_t : @first_q_end
                e > s ? e - s : 0
              else
                IntervalUnion.length(@query_intervals, @start_t, end_t)
              end
      StandaloneReport.new(
        run, pid, @lane, @span, @kind, @operation, @statement, @source, outcome, inc,
        elapsed, @query_count, q_dur, @query_inclusive_us,
        @slowest_query_id, @slowest_query_us, @transaction_count, @dropped_spans
      )
    end
  end

  class Open
    attr_reader :span, :kind, :t, :method, :route, :name, :operation, :statement, :cache,
      :depth, :source, :dropped, :child_intervals

    def initialize(span, kind, t, method, route, name, operation, statement, cache, depth, source, dropped = false)
      @span = span
      @kind = kind
      @t = t
      @method = method
      @route = route
      @name = name
      @operation = operation
      @statement = statement
      @cache = cache
      @depth = depth
      @source = source
      @dropped = dropped
      @child_intervals = nil
    end

    def add_child_interval(start_t, end_t)
      return unless @kind == "phase"

      @child_intervals = [] if @child_intervals.nil?
      @child_intervals << Interval.new(start_t, end_t)
    end
  end

  # Open spans and active request stack of one worker (thread or fiber).
  class Lane
    attr_reader :id, :stack, :requests, :scopes
    attr_accessor :next_span, :standalone

    def initialize(id)
      @id = id
      @stack = []
      @requests = []
      @scopes = []
      @standalone = nil
      @next_span = 1
    end
  end

  # The one optional observer a host holds. It owns correlation: hosts pass only
  # allowlisted scalars, never requests, statements, SQL or handles.
  class Sink
    attr_reader :run, :pid, :capacity, :orphans, :skipped, :internal_errors, :write_errors,
      :dropped_spans, :dropped_routes, :dropped_statements, :export_dropped,
      :max_requests, :max_spans_per_request, :max_routes, :max_statements,
      :max_export_bytes, :capture_source

    def initialize(clock = Clock.new, run = "run", pid = 0, capacity = DEFAULT_CAPACITY,
                   max_requests: DEFAULT_MAX_REQUESTS,
                   max_spans_per_request: DEFAULT_MAX_SPANS_PER_REQUEST,
                   max_routes: DEFAULT_MAX_ROUTES,
                   max_statements: DEFAULT_MAX_STATEMENTS,
                   max_export_bytes: DEFAULT_MAX_EXPORT_BYTES,
                   report_io: nil,
                   capture_path: nil,
                   max_file_bytes: CaptureWriter::DEFAULT_MAX_BYTES,
                   max_files: CaptureWriter::DEFAULT_MAX_FILES,
                   capture_source: false,
                   app_root: nil)
      @clock = clock
      @run = Sanitize.run_id(run)
      @pid = Sanitize.int_or(pid, 0)
      @capacity = Sanitize.int_or(capacity, DEFAULT_CAPACITY)
      @max_requests = Sanitize.int_or(max_requests, DEFAULT_MAX_REQUESTS)
      @max_spans_per_request = Sanitize.int_or(max_spans_per_request, DEFAULT_MAX_SPANS_PER_REQUEST)
      @max_routes = Sanitize.int_or(max_routes, DEFAULT_MAX_ROUTES)
      @max_statements = Sanitize.int_or(max_statements, DEFAULT_MAX_STATEMENTS)
      @max_export_bytes = Sanitize.int_or(max_export_bytes, DEFAULT_MAX_EXPORT_BYTES)
      @report_io = report_io
      @capture_writer = capture_path ? CaptureWriter.new(capture_path, max_file_bytes, max_files) : nil
      @capture_source = capture_source == true
      @app_root = app_root
      @attached = false
      @detached = false
      @origin = clock.now_us
      @event_ring = EventRing.new(@capacity)
      @request_ring = RequestRing.new(@max_requests)
      @standalone_ring = StandaloneRing.new(@max_requests)
      @lanes = {}
      @lane_ids = 0
      @known_routes = {}
      @known_statements = {}
      @busy = false
      @orphans = 0
      @skipped = 0
      @internal_errors = 0
      @write_errors = 0
      @dropped_spans = 0
      @dropped_routes = 0
      @dropped_statements = 0
      @export_dropped = 0
      @fork_pid = Process.pid
      return unless RUBY_ENGINE != "spinel"

      @mutex = Mutex.new
      @busy_key = :"__spin_profiler_busy_#{object_id}"
    end

    def attached? = @attached
    def detached? = @detached

    def mark_attached
      sync do
        @attached = true
        @detached = false
      end
      self
    end

    def mark_detached
      sync { @detached = true }
      self
    end

    def begin_scope
      check_fork!
      scope = nil
      sync do
        ln = lane
        scope = ScopeCapture.new(@event_ring.dropped, @dropped_spans, ln.next_span)
        scope.start_orphans = @orphans
        ln.scopes << scope
      end
      scope
    end

    def end_scope(scope)
      check_fork!
      sync do
        ln = lane
        idx = ln.scopes.length - 1
        while idx >= 0
          if ln.scopes[idx].equal?(scope)
            ln.scopes.delete_at(idx)
            break
          end
          idx -= 1
        end
        scope.dropped_events = @event_ring.dropped - scope.start_dropped_events
        scope.dropped_spans = @dropped_spans - scope.start_dropped_spans
        scope.incomplete = true if @orphans > scope.start_orphans || unclosed_scope_spans?(ln, scope)
      end
      scope
    end

    def diagnostics(n_plus_one_threshold: DEFAULT_N_PLUS_ONE_THRESHOLD,
                    repeated_write_threshold: DEFAULT_REPEATED_WRITE_THRESHOLD,
                    slow_query_us: DEFAULT_SLOW_QUERY_US,
                    min_samples: DEFAULT_MIN_SAMPLES,
                    suppress: nil,
                    max_groups: DEFAULT_MAX_DIAGNOSTIC_GROUPS,
                    max_warnings: DEFAULT_MAX_DIAGNOSTIC_WARNINGS)
      Diagnostics.analyze(
        requests,
        n_plus_one_threshold:,
        repeated_write_threshold:,
        slow_query_us:,
        min_samples:,
        suppress:,
        max_groups:,
        max_warnings:
      )
    end

    def dropped
      out = 0
      sync { out = @event_ring.dropped }
      out
    end

    def dropped_requests
      out = 0
      sync { out = @request_ring.dropped }
      out
    end

    def dropped_standalone
      out = 0
      sync { out = @standalone_ring.dropped }
      out
    end

    def events
      check_fork!
      out = []
      sync { out = @event_ring.to_a }
      out
    end

    def requests
      check_fork!
      out = []
      sync { out = @request_ring.to_a }
      out
    end

    def standalone
      check_fork!
      out = []
      sync { out = @standalone_ring.to_a }
      out
    end

    def last_request
      check_fork!
      out = nil
      sync { out = @request_ring.last }
      out
    end

    attr_reader :capture_writer

    # Subclasses see each event once it is recorded. The hook may call an instrumented
    # host: those nested callbacks are skipped, not recorded.
    def on_event(event); end

    # Subclasses see each completed request summary.
    def on_request(report); end

    # Subclasses see each completed standalone trace summary.
    def on_standalone(report); end

    # Call in a forked child: drops events, requests and open spans, keeps the configuration.
    def reset_after_fork(run = @run, pid = nil)
      new_pid = pid.nil? ? Process.pid : Sanitize.int_or(pid, 0)
      @mutex = Mutex.new if RUBY_ENGINE != "spinel"
      @fork_pid = Process.pid
      reset_state!(Sanitize.run_id(run), new_pid)
      nil
    end

    def hello(host, capabilities)
      guard do
        ev = nil
        sync do
          @attached = true
          @detached = false
          e = Event.new("hello", 0, 0, 0, elapsed)
          e.fill("", "", Sanitize.hello_name(host, capabilities), 0, "", -1, -1, "", 0, "", "")
          store_event(e)
          ev = e
        end
        notify_event(ev) if ev
      end
    end

    def request_start(method, route)
      guard do
        ev = nil
        sync do
          m = Sanitize.method_ok(method)
          r = cap_route(Sanitize.route_ok(route))
          ev = open_span("request", m, r, "", "", -1, "", 0, "")
        end
        notify_event(ev) if ev
      end
    end

    def request_finish(status, outcome)
      guard do
        st = Sanitize.int_or(status, 0)
        st = 0 if st < 0 || st > 999
        close_and_notify("request", st, -1, outcome)
      end
    end

    def phase_start(name)
      guard do
        ev = nil
        sync do
          ev = open_span("phase", "", "", Sanitize.ident(name, 64, "other"), "", -1, "", 0, "")
        end
        on_event(ev) if ev
      end
    end

    def phase_finish(outcome) = guard { close_and_notify("phase", 0, -1, outcome) }

    def query_start(statement, operation, cache, source)
      guard do
        ev = nil
        src = resolve_source(source)
        sync do
          op = Sanitize.operation_ok(operation)
          c = Sanitize.cache_ok(cache)
          stmt = cap_statement(Sanitize.int_or(statement, -1))
          ev = open_span("query", "", "", "", op, stmt, c, 0, src)
        end
        on_event(ev) if ev
      end
    end

    def query_finish(rows, outcome)
      guard do
        r = Sanitize.int_or(rows, -1)
        r = -1 if r < -1
        close_and_notify("query", 0, r, outcome)
      end
    end

    def transaction_start(depth, source)
      guard do
        ev = nil
        src = resolve_source(source)
        sync do
          d = Sanitize.int_or(depth, 1)
          d = 1 if d < 1
          ev = open_span("transaction", "", "", "", "", -1, "", d, src)
        end
        on_event(ev) if ev
      end
    end

    def transaction_finish(outcome) = guard { close_and_notify("transaction", 0, -1, outcome) }

    # Ends every open span as "incomplete" (detach, shutdown, abandoned request).
    def close_open
      check_fork!
      events_out = []
      reqs_out = []
      standalones_out = []
      sync do
        @lanes.each_value do |ln|
          close_span_in(ln, ln.stack.length, "incomplete", 0, -1, events_out, reqs_out, standalones_out)
        end
      end
      notify_batch(events_out, reqs_out, standalones_out)
      nil
    end

    # Close any opt-in capture file handle.
    def close
      sync do
        @capture_writer.close if @capture_writer
      end
      nil
    end

    # Bounded JSONL export respecting max_export_bytes (keeps newest events that fit).
    def to_jsonl(max_bytes = @max_export_bytes)
      check_fork!
      list = []
      sync { list = @event_ring.to_a }
      return "" if list.empty?

      limit = Sanitize.int_or(max_bytes, @max_export_bytes)
      return "" if limit <= 0

      lines = []
      i = 0
      while i < list.length
        lines << list[i].to_json(@run, @pid) + "\n"
        i += 1
      end
      # Fit newest suffix within limit
      total = 0
      kept = []
      j = lines.length - 1
      while j >= 0
        sz = lines[j].bytesize
        break unless total + sz <= limit

        kept << lines[j]
        total += sz

        j -= 1
      end
      dropped_here = lines.length - kept.length
      sync { @export_dropped += dropped_here } if dropped_here > 0
      kept.reverse!
      kept.join
    end

    # Versioned JSON report of retained requests and standalone traces.
    def to_report_json
      check_fork!
      reqs = nil
      stans = nil
      ev_count = 0
      d_ev = 0
      d_req = 0
      d_sp = 0
      d_rt = 0
      d_st = 0
      orph = 0
      sync do
        reqs = @request_ring.to_a
        stans = @standalone_ring.to_a
        ev_count = @event_ring.length
        d_ev = @event_ring.dropped
        d_req = @request_ring.dropped
        d_sp = @dropped_spans
        d_rt = @dropped_routes
        d_st = @dropped_statements
        orph = @orphans
      end
      inc_count = 0
      reqs_json = []
      i = 0
      while i < reqs.length
        r = reqs[i]
        inc_count += 1 if r.incomplete?
        reqs_json << r.to_json
        i += 1
      end
      stans_json = []
      j = 0
      while j < stans.length
        st = stans[j]
        inc_count += 1 if st.incomplete?
        stans_json << st.to_json
        j += 1
      end
      s = "{\"report_version\":#{REPORT_VERSION},\"event_schema\":#{SCHEMA}"
      s += ",\"summary\":{\"request_count\":#{reqs.length},\"standalone_count\":#{stans.length}"
      s += ",\"incomplete_count\":#{inc_count},\"event_count\":#{ev_count},\"orphans\":#{orph}"
      s += ",\"dropped\":{\"events\":#{d_ev},\"requests\":#{d_req},\"spans\":#{d_sp}"
      s += ",\"routes\":#{d_rt},\"statements\":#{d_st}}}"
      s += ",\"requests\":[#{reqs_json.join(",")}]"
      s += ",\"standalone\":[#{stans_json.join(",")}]}"
      s
    end

    private

    def sync
      if RUBY_ENGINE == "spinel"
        yield
      else
        @mutex.synchronize { yield }
      end
      nil
    end

    def check_fork!
      # Natively too: a forking server's workers share one capture, told apart by pid.
      cur = Process.pid
      return if cur == @fork_pid

      @fork_pid = cur
      @mutex = Mutex.new if RUBY_ENGINE != "spinel"
      reset_state!(@run, cur)
    end

    def reset_state!(run, pid)
      @run = run
      @pid = pid
      @event_ring.clear
      @request_ring.clear
      @standalone_ring.clear
      @lanes = {}
      @lane_ids = 0
      @known_routes = {}
      @known_statements = {}
      @origin = @clock.now_us
      @orphans = 0
      @skipped = 0
      @internal_errors = 0
      @write_errors = 0
      @dropped_spans = 0
      @dropped_routes = 0
      @dropped_statements = 0
      @export_dropped = 0
      @capture_writer.reset_after_fork if @capture_writer
    end

    def guard
      check_fork!
      if RUBY_ENGINE == "spinel"
        if @busy
          @skipped += 1
          return nil
        end
        @busy = true
        begin
          yield
        rescue StandardError
          @internal_errors += 1
        ensure
          @busy = false
        end
        nil
      else
        if Thread.current[@busy_key]
          @mutex.synchronize { @skipped += 1 }
          return nil
        end
        Thread.current[@busy_key] = true
        begin
          yield
        rescue StandardError
          begin
            @mutex.synchronize { @internal_errors += 1 }
          rescue StandardError
          end
        ensure
          Thread.current[@busy_key] = nil
        end
        nil
      end
    end

    def elapsed = @clock.now_us - @origin

    def lane
      key = RUBY_ENGINE == "spinel" ? 0 : Fiber.current.object_id
      found = @lanes[key]
      return found if found

      prune_idle_lanes if @lanes.length >= DEFAULT_MAX_LANES
      @lane_ids += 1
      @lanes[key] = Lane.new(@lane_ids)
    end

    def prune_idle_lanes
      idle_key = nil
      @lanes.each do |k, ln|
        if ln.stack.empty? && ln.requests.empty? && ln.scopes.empty? && ln.standalone.nil?
          idle_key = k
          break
        end
      end
      @lanes.delete(idle_key) unless idle_key.nil?
    end

    def resolve_source(source)
      return Sanitize.source_ok(source) if source.is_a?(String) && !source.empty?

      explicit = SpinProfiler.current_source_label
      return explicit unless explicit.empty?
      return SpinProfiler.capture_app_source(@app_root) if @capture_source

      ""
    end

    def notify_scopes_event(ln)
      return if ln.scopes.empty?

      i = 0
      while i < ln.scopes.length
        ln.scopes[i].record_event
        i += 1
      end
    end

    def notify_scopes_incomplete(ln)
      return if ln.scopes.empty?

      i = 0
      while i < ln.scopes.length
        ln.scopes[i].incomplete = true
        i += 1
      end
    end

    def notify_scopes_query(ln, sample, in_request)
      return if ln.scopes.empty?

      i = 0
      while i < ln.scopes.length
        ln.scopes[i].record_query(sample, in_request)
        i += 1
      end
    end

    def notify_scopes_request(ln, req)
      return if ln.scopes.empty?

      i = 0
      while i < ln.scopes.length
        ln.scopes[i].record_request(req)
        i += 1
      end
    end

    def notify_scopes_span_close(ln, span_id)
      return if ln.scopes.empty?

      i = 0
      while i < ln.scopes.length
        sc = ln.scopes[i]
        sc.incomplete = true if span_id < sc.start_next_span
        i += 1
      end
    end

    def unclosed_scope_spans?(ln, scope)
      i = 0
      while i < ln.stack.length
        frame = ln.stack[i]
        return true if !frame.dropped && frame.span >= scope.start_next_span

        i += 1
      end
      false
    end

    def cap_route(route)
      return route if route == "(unmatched)" || route == "(other)" || route == "(redacted)"
      return route if @known_routes[route]

      if @known_routes.length >= @max_routes
        @dropped_routes += 1
        return "(other)"
      end
      @known_routes[route] = true
      route
    end

    def cap_statement(stmt)
      return -1 if stmt < 0
      return stmt if @known_statements[stmt]

      if @known_statements.length >= @max_statements
        @dropped_statements += 1
        return -1
      end
      @known_statements[stmt] = true
      stmt
    end

    def open_span(kind, method, route, name, operation, statement, cache, depth, source)
      ln = lane
      parent = ln.stack.empty? ? 0 : ln.stack.last.span
      t = elapsed

      # Enforce stack depth cap to protect against unbounded nesting / leaked spans.
      if ln.stack.length >= DEFAULT_MAX_STACK_DEPTH
        @dropped_spans += 1
        cur_req = ln.requests.last
        if cur_req
          cur_req.dropped_spans += 1
          cur_req.incomplete = true
        elsif ln.standalone
          ln.standalone.dropped_spans += 1
          ln.standalone.incomplete = true
        end
        return nil
      end

      # Enforce per-request / per-standalone child span cap.
      if kind != "request"
        cur_req = ln.requests.last
        if cur_req
          if cur_req.spans_recorded >= @max_spans_per_request
            @dropped_spans += 1
            cur_req.dropped_spans += 1
            cur_req.incomplete = true
            ln.stack << Open.new(0, kind, t, method, route, name, operation, statement, cache, depth, source, true)
            return nil
          end
          cur_req.spans_recorded += 1
        elsif ln.standalone
          if ln.standalone.spans_recorded >= @max_spans_per_request
            @dropped_spans += 1
            ln.standalone.dropped_spans += 1
            ln.standalone.incomplete = true
            ln.stack << Open.new(0, kind, t, method, route, name, operation, statement, cache, depth, source, true)
            return nil
          end
          ln.standalone.spans_recorded += 1
        end
      end

      id = ln.next_span
      ln.next_span += 1
      ln.stack << Open.new(id, kind, t, method, route, name, operation, statement, cache, depth, source, false)

      if kind == "request"
        ln.requests << ActiveRequest.new(id, parent, ln.id, method, route, t)
      elsif kind == "transaction" && ln.requests.empty? && ln.standalone.nil?
        ln.standalone = ActiveStandalone.new(id, ln.id, kind, operation, statement, source, t)
      end

      e = Event.new(kind + ".start", ln.id, id, parent, t)
      e.fill(method, route, name, 0, operation, statement, -1, cache, depth, source, "")
      store_event(e)
      notify_scopes_event(ln)
      e
    end

    def close_and_notify(kind, status, rows, outcome)
      single_ev = nil
      single_req = nil
      single_stan = nil
      events_out = nil
      reqs_out = nil
      standalones_out = nil
      sync do
        ln = lane
        top = ln.stack.length - 1
        if top >= 0 && ln.stack[top].kind == kind
          # Fast path: matching span is on top of stack (zero Array allocations).
          o = ln.stack.pop
          unless o.dropped
            parent_frame = ln.stack.empty? ? nil : ln.stack.last
            parent = parent_frame.nil? ? 0 : parent_frame.span
            t = elapsed
            dur = t > o.t ? t - o.t : 0
            parent_frame.add_child_interval(o.t, t) unless parent_frame.nil?
            out_ok = Sanitize.outcome_ok(outcome)
            e = Event.new(o.kind + ".finish", ln.id, o.span, parent, t)
            e.fill(o.method, o.route, o.name, status, o.operation, o.statement, rows, o.cache, o.depth, o.source, out_ok)
            e.dur = dur
            store_event(e)
            notify_scopes_event(ln)
            notify_scopes_span_close(ln, o.span)
            single_ev = e

            if o.kind == "request"
              req = ln.requests.pop
              if req
                single_req = req.finalize(@run, @pid, status, out_ok, t)
                @request_ring.push(single_req)
                notify_scopes_request(ln, single_req)
              end
            else
              cur_req = ln.requests.last
              if o.kind == "query" && !ln.scopes.empty?
                notify_scopes_query(ln, QuerySample.new(o.statement, o.operation, o.source, dur, out_ok, rows), !cur_req.nil?)
              end
              if cur_req
                if o.kind == "phase"
                  child_us = IntervalUnion.length(o.child_intervals, o.t, t)
                  self_us = dur > child_us ? dur - child_us : 0
                  cur_req.add_phase(o.name, o.t, t, self_us)
                elsif o.kind == "query"
                  cur_req.add_query(o.statement, o.t, t, o.operation, o.source, out_ok, rows)
                elsif o.kind == "transaction"
                  cur_req.add_transaction
                end
              elsif ln.standalone
                st = ln.standalone
                if o.kind == "query"
                  st.add_query(o.statement, o.t, t)
                elsif o.kind == "transaction"
                  st.add_transaction
                end
                if o.span == st.span
                  single_stan = st.finalize(@run, @pid, out_ok, t)
                  @standalone_ring.push(single_stan)
                  ln.standalone = nil
                end
              elsif o.kind == "query"
                single_stan = StandaloneReport.new(
                  @run, @pid, ln.id, o.span, "query", o.operation, o.statement, o.source,
                  out_ok, false, dur, 1, dur, dur, o.statement, dur, 0, 0
                )
                @standalone_ring.push(single_stan)
              end
            end
          end
        else
          i = top - 1
          i -= 1 while i >= 0 && ln.stack[i].kind != kind
          if i < 0
            @orphans += 1
          else
            events_out = []
            reqs_out = []
            standalones_out = []
            close_span_in(ln, top - i, "incomplete", 0, -1, events_out, reqs_out, standalones_out)
            finish_top(ln, status, rows, Sanitize.outcome_ok(outcome), events_out, reqs_out, standalones_out)
          end
        end
      end

      if single_ev
        on_event(single_ev)
        if single_req
          emit_report_line(single_req.to_line(@event_ring.dropped)) unless @report_io.nil?
          on_request(single_req)
        elsif single_stan
          emit_report_line(single_stan.to_line(@event_ring.dropped)) unless @report_io.nil?
          on_standalone(single_stan)
        end
      elsif events_out
        notify_batch(events_out, reqs_out, standalones_out)
      end
    end

    # Closes the top count spans as abandoned.
    def close_span_in(ln, count, outcome, status, rows, events_out, reqs_out, standalones_out)
      count.times { finish_top(ln, status, rows, outcome, events_out, reqs_out, standalones_out) }
    end

    def finish_top(ln, status, rows, outcome, events_out, reqs_out, standalones_out)
      o = ln.stack.pop
      return if o.dropped

      parent_frame = ln.stack.empty? ? nil : ln.stack.last
      parent = parent_frame.nil? ? 0 : parent_frame.span
      t = elapsed
      dur = t > o.t ? t - o.t : 0
      parent_frame.add_child_interval(o.t, t) unless parent_frame.nil?

      e = Event.new(o.kind + ".finish", ln.id, o.span, parent, t)
      e.fill(o.method, o.route, o.name, status, o.operation, o.statement, rows, o.cache, o.depth, o.source, outcome)
      e.dur = dur
      store_event(e)
      notify_scopes_event(ln)
      notify_scopes_span_close(ln, o.span)
      notify_scopes_incomplete(ln) if outcome == "incomplete"
      events_out << e

      if o.kind == "request"
        req = ln.requests.pop
        if req
          rep = req.finalize(@run, @pid, status, outcome, t)
          @request_ring.push(rep)
          notify_scopes_request(ln, rep)
          reqs_out << rep
        end
      else
        cur_req = ln.requests.last
        if o.kind == "query" && !ln.scopes.empty?
          notify_scopes_query(ln, QuerySample.new(o.statement, o.operation, o.source, dur, outcome, rows), !cur_req.nil?)
        end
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
            rep = st.finalize(@run, @pid, outcome, t)
            @standalone_ring.push(rep)
            standalones_out << rep
            ln.standalone = nil
          end
        elsif o.kind == "query"
          rep = StandaloneReport.new(
            @run, @pid, ln.id, o.span, "query", o.operation, o.statement, o.source,
            outcome, outcome == "incomplete", dur, 1, dur, dur, o.statement, dur, 0, 0
          )
          @standalone_ring.push(rep)
          standalones_out << rep
        end
      end
    end

    def store_event(e)
      @event_ring.push(e)
      return unless @capture_writer

      was_disabled = @capture_writer.disabled?
      ok = @capture_writer.write_line(e.to_json(@run, @pid) + "\n")
      @write_errors += 1 if !ok && !was_disabled && @capture_writer.disabled?
    end

    def notify_event(ev) = on_event(ev)

    def notify_batch(events_out, reqs_out, standalones_out)
      if events_out
        i = 0
        while i < events_out.length
          on_event(events_out[i])
          i += 1
        end
      end
      if reqs_out
        j = 0
        while j < reqs_out.length
          rep = reqs_out[j]
          emit_report_line(rep.to_line(@event_ring.dropped)) unless @report_io.nil?
          on_request(rep)
          j += 1
        end
      end
      return unless standalones_out

      k = 0
      while k < standalones_out.length
        rep = standalones_out[k]
        emit_report_line(rep.to_line(@event_ring.dropped)) unless @report_io.nil?
        on_standalone(rep)
        k += 1
      end
    end

    def emit_report_line(line)
      return if @report_io.nil?

      @report_io.puts(line)
    rescue StandardError
      sync { @write_errors += 1 }
    end
  end

  # Convenience collector subclass for local development with keyword-first options.
  # Output and local file storage remain strictly opt-in (default nil).
  class Collector < Sink
    def initialize(clock: Clock.new, run: "dev", pid: nil, capacity: DEFAULT_CAPACITY,
                   max_requests: DEFAULT_MAX_REQUESTS,
                   max_spans_per_request: DEFAULT_MAX_SPANS_PER_REQUEST,
                   max_routes: DEFAULT_MAX_ROUTES,
                   max_statements: DEFAULT_MAX_STATEMENTS,
                   max_export_bytes: DEFAULT_MAX_EXPORT_BYTES,
                   report_io: nil,
                   capture_path: nil,
                   max_file_bytes: CaptureWriter::DEFAULT_MAX_BYTES,
                   max_files: CaptureWriter::DEFAULT_MAX_FILES,
                   capture_source: false,
                   app_root: nil)
      resolved_pid = pid.nil? ? Process.pid : pid
      super(
        clock, run, resolved_pid, capacity,
        max_requests:,
        max_spans_per_request:,
        max_routes:,
        max_statements:,
        max_export_bytes:,
        report_io:,
        capture_path:,
        max_file_bytes:,
        max_files:,
        capture_source:,
        app_root:
      )
    end
  end

  # Explicit boot-time attachment to Road, Spinoff, or both. Never attaches implicitly.
  def self.attach(sink, road: nil, db: nil, dbs: nil)
    sink.mark_attached if sink
    road.observer = sink unless road.nil?
    db.observer = sink unless db.nil?
    unless dbs.nil?
      i = 0
      while i < dbs.length
        dbs[i].observer = sink
        i += 1
      end
    end
    sink
  end

  # Explicit detachment. Closes open spans as incomplete and closes capture files.
  def self.detach(sink = nil, road: nil, db: nil, dbs: nil, close_open: true)
    road.observer = nil unless road.nil?
    db.observer = nil unless db.nil?
    unless dbs.nil?
      i = 0
      while i < dbs.length
        dbs[i].observer = nil
        i += 1
      end
    end
    unless sink.nil?
      sink.close_open if close_open
      sink.close
      sink.mark_detached
    end
    nil
  end
end
