# frozen_string_literal: true

# Opt-in block performance assertions (`assert_queries`, `assert_no_n_plus_one`).
# Distinguishes disabled, missing, and truncated captures from a clean pass,
# and always cleans up assertion scopes on exceptions.
module SpinProfiler
  class AssertionError < StandardError
    attr_reader :status, :result

    def initialize(message, status: "fail", result: nil)
      @status = status
      @result = result || {}
      super(message)
    end
  end

  class CaptureError < AssertionError
  end

  # Active per-lane assertion capture window.
  class ScopeCapture
    attr_reader :queries, :requests, :standalone_queries, :events_seen,
      :start_dropped_events, :start_dropped_spans, :start_next_span
    attr_accessor :dropped_events, :dropped_spans, :incomplete, :start_orphans

    def initialize(start_dropped_events, start_dropped_spans, start_next_span = 0)
      @start_dropped_events = start_dropped_events
      @start_dropped_spans = start_dropped_spans
      @start_next_span = start_next_span
      @start_orphans = 0
      @queries = []
      @requests = []
      @standalone_queries = []
      @events_seen = 0
      @dropped_events = 0
      @dropped_spans = 0
      @incomplete = false
    end

    def record_event = @events_seen += 1

    def record_query(sample, in_request)
      @queries << sample
      @standalone_queries << sample unless in_request
    end

    def record_request(req)
      @requests << req
      @incomplete = true if req.incomplete?
    end

    def app_query_count = QuerySample.app_count(@queries)
  end

  # Synthetic single-scope RequestReport adapter so Diagnostics can analyze a block scope.
  class ScopeRequest
    attr_reader :method, :route, :span, :query_samples

    def initialize(query_samples)
      @method = "OTHER"
      @route = "(scope)"
      @span = 0
      @query_samples = query_samples
    end
  end

  def self.validate_capture!(sink, scope, allow_empty)
    if sink.nil?
      raise CaptureError.new(
        "spin-profiler capture disabled: sink is nil",
        status: "disabled",
        result: { "status" => "disabled", "reason" => "sink_nil" }
      )
    end
    if sink.capacity <= 0 || scope.dropped_events > 0 || scope.dropped_spans > 0 || scope.incomplete
      raise CaptureError.new(
        "spin-profiler capture truncated: dropped_events=#{scope.dropped_events} " \
        "dropped_spans=#{scope.dropped_spans} incomplete=#{scope.incomplete}",
        status: "truncated",
        result: {
          "status" => "truncated",
          "dropped_events" => scope.dropped_events,
          "dropped_spans" => scope.dropped_spans,
          "incomplete" => scope.incomplete
        }
      )
    end
    return unless sink.detached? || (!sink.attached? && scope.events_seen == 0) || (!allow_empty && scope.events_seen == 0)

    reason = sink.detached? ? "sink_detached" : "no_events_observed"
    raise CaptureError.new(
      "spin-profiler capture missing: #{reason}",
      status: "missing",
      result: { "status" => "missing", "reason" => reason, "events_seen" => scope.events_seen }
    )
  end

  # Asserts that at most `max` non-transaction-control SQL queries run in the block.
  def self.assert_queries(sink, max:, allow_empty: true)
    if sink.nil?
      raise CaptureError.new(
        "spin-profiler capture disabled: sink is nil",
        status: "disabled",
        result: { "status" => "disabled", "reason" => "sink_nil", "max" => max }
      )
    end
    scope = sink.begin_scope
    value = begin
      yield
    ensure
      sink.end_scope(scope)
    end

    validate_capture!(sink, scope, allow_empty)
    actual = scope.app_query_count
    if actual > max
      raise AssertionError.new(
        "spin-profiler assert_queries failed: executed #{actual} queries (max #{max})",
        status: "fail",
        result: {
          "status" => "fail",
          "check" => "assert_queries",
          "actual" => actual,
          "max" => max
        }
      )
    end
    value
  end

  # Asserts that no possible N+1 query pattern runs in the block.
  def self.assert_no_n_plus_one(sink, threshold: DEFAULT_N_PLUS_ONE_THRESHOLD,
                                repeated_write_threshold: 0, suppress: nil, allow_empty: true)
    if sink.nil?
      raise CaptureError.new(
        "spin-profiler capture disabled: sink is nil",
        status: "disabled",
        result: { "status" => "disabled", "reason" => "sink_nil", "threshold" => threshold }
      )
    end
    scope = sink.begin_scope
    value = begin
      yield
    ensure
      sink.end_scope(scope)
    end

    validate_capture!(sink, scope, allow_empty)
    targets = []
    if scope.requests.empty?
      targets << ScopeRequest.new(scope.queries)
    else
      i = 0
      while i < scope.requests.length
        targets << scope.requests[i]
        i += 1
      end
      targets << ScopeRequest.new(scope.standalone_queries) unless scope.standalone_queries.empty?
    end
    diag = Diagnostics.analyze(
      targets,
      n_plus_one_threshold: threshold,
      repeated_write_threshold:,
      slow_query_us: 0,
      min_samples: 1,
      suppress:
    )
    if diag.dropped_groups > 0 || diag.dropped_warnings > 0
      raise CaptureError.new(
        "spin-profiler capture truncated: diagnostic cardinality exceeded " \
        "(dropped_groups=#{diag.dropped_groups} dropped_warnings=#{diag.dropped_warnings})",
        status: "truncated",
        result: {
          "status" => "truncated",
          "dropped_groups" => diag.dropped_groups,
          "dropped_warnings" => diag.dropped_warnings
        }
      )
    end
    unless diag.empty?
      lines = []
      i = 0
      while i < diag.diagnostics.length
        lines << diag.diagnostics[i].to_line
        i += 1
      end
      raise AssertionError.new(
        "spin-profiler assert_no_n_plus_one failed (#{diag.diagnostics.length} finding(s)):\n#{lines.join("\n")}",
        status: "fail",
        result: {
          "status" => "fail",
          "check" => "assert_no_n_plus_one",
          "threshold" => threshold,
          "diagnostics" => diag.diagnostics.map(&:to_h)
        }
      )
    end
    value
  end

  # Validates sizes (at least two strictly increasing positive integers) and allowance (>= 0).
  def self.validate_growth_options(sizes, max_increase)
    unless sizes.is_a?(Array) && sizes.length >= 2
      raise ArgumentError, "spin-profiler assert_query_growth requires at least two strictly increasing positive integers for sizes"
    end

    validated = []
    prev = 0
    i = 0
    while i < sizes.length
      val = sizes[i]
      unless val.is_a?(Integer) && val > prev
        raise ArgumentError, "spin-profiler assert_query_growth requires strictly increasing positive integers for sizes"
      end

      validated << val
      prev = val
      i += 1
    end

    unless max_increase.is_a?(Integer) && max_increase >= 0
      raise ArgumentError, "spin-profiler assert_query_growth requires a non-negative integer for max_increase"
    end

    validated
  end

  def self.check_query_growth!(sizes, counts, max_increase)
    baseline = counts[0]
    limit = baseline + max_increase
    offending = []
    j = 1
    while j < counts.length
      offending << sizes[j] if counts[j] > limit
      j += 1
    end
    return if offending.empty?

    pairs = []
    k = 0
    while k < sizes.length
      pairs << "#{sizes[k]}=>#{counts[k]}"
      k += 1
    end
    raise AssertionError.new(
      "spin-profiler assert_query_growth failed: queries grew beyond baseline #{baseline} + #{max_increase} " \
      "(limit #{limit}) at sizes [#{offending.join(", ")}]: #{pairs.join(", ")}",
      status: "fail",
      result: {
        "status" => "fail",
        "check" => "assert_query_growth",
        "sizes" => sizes,
        "counts" => counts,
        "baseline" => baseline,
        "max_increase" => max_increase,
        "limit" => limit,
        "offending_sizes" => offending
      }
    )
  end

  # Runs the block once per size in ascending order and fails if any size executes more than
  # the first size's non-transaction query count plus `max_increase`.
  def self.assert_query_growth(sink, sizes:, max_increase: 0)
    raise ArgumentError, "spin-profiler assert_query_growth requires a block" unless block_given?

    validated_sizes = validate_growth_options(sizes, max_increase)
    if sink.nil?
      raise CaptureError.new(
        "spin-profiler capture disabled: sink is nil",
        status: "disabled",
        result: {
          "status" => "disabled",
          "reason" => "sink_nil",
          "sizes" => validated_sizes,
          "max_increase" => max_increase
        }
      )
    end

    counts = []
    last_value = nil
    i = 0
    while i < validated_sizes.length
      scope = sink.begin_scope
      last_value = begin
        yield validated_sizes[i]
      ensure
        sink.end_scope(scope)
      end
      validate_capture!(sink, scope, false)
      counts << scope.app_query_count
      i += 1
    end

    check_query_growth!(validated_sizes, counts, max_increase)
    last_value
  end

  # Optional mixin for test suites (uses `profiler_sink` or explicit `sink:` keyword).
  module Assertions
    def assert_queries(max:, sink: nil, allow_empty: true, &block)
      target = sink.nil? ? default_profiler_sink : sink
      SpinProfiler.assert_queries(target, max:, allow_empty:, &block)
    end

    def assert_no_n_plus_one(threshold: DEFAULT_N_PLUS_ONE_THRESHOLD, repeated_write_threshold: 0,
                             suppress: nil, sink: nil, allow_empty: true, &block)
      target = sink.nil? ? default_profiler_sink : sink
      SpinProfiler.assert_no_n_plus_one(
        target,
        threshold:,
        repeated_write_threshold:,
        suppress:,
        allow_empty:,
        &block
      )
    end

    def assert_query_growth(sizes:, max_increase: 0, sink: nil, &block)
      target = sink.nil? ? default_profiler_sink : sink
      SpinProfiler.assert_query_growth(target, sizes:, max_increase:, &block)
    end

    private

    def default_profiler_sink = defined?(profiler_sink) ? profiler_sink : nil
  end
end
