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
    attr_reader :queries, :requests, :standalone_queries, :events_seen
    attr_accessor :dropped_events, :dropped_spans, :incomplete

    def initialize(start_dropped_events, start_dropped_spans)
      @start_dropped_events = start_dropped_events
      @start_dropped_spans = start_dropped_spans
      @queries = []
      @requests = []
      @standalone_queries = []
      @events_seen = 0
      @dropped_events = 0
      @dropped_spans = 0
      @incomplete = false
    end

    def start_dropped_events = @start_dropped_events
    def start_dropped_spans = @start_dropped_spans

    def record_event
      @events_seen += 1
    end

    def record_query(sample, in_request)
      @queries << sample
      @standalone_queries << sample unless in_request
    end

    def record_request(req)
      @requests << req
      @incomplete = true if req.incomplete?
    end

    def app_query_count
      n = 0
      i = 0
      while i < @queries.length
        n += 1 unless @queries[i].tx_control?
        i += 1
      end
      n
    end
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
    if sink.detached? || (!sink.attached? && scope.events_seen == 0) || (!allow_empty && scope.events_seen == 0)
      reason = sink.detached? ? "sink_detached" : "no_events_observed"
      raise CaptureError.new(
        "spin-profiler capture missing: #{reason}",
        status: "missing",
        result: { "status" => "missing", "reason" => reason, "events_seen" => scope.events_seen }
      )
    end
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
      repeated_write_threshold: repeated_write_threshold,
      slow_query_us: 0,
      min_samples: 1,
      suppress: suppress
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

  # Optional mixin for test suites (uses `profiler_sink` or explicit `sink:` keyword).
  module Assertions
    def assert_queries(max:, sink: nil, allow_empty: true, &block)
      target = sink.nil? ? default_profiler_sink : sink
      SpinProfiler.assert_queries(target, max: max, allow_empty: allow_empty, &block)
    end

    def assert_no_n_plus_one(threshold: DEFAULT_N_PLUS_ONE_THRESHOLD, repeated_write_threshold: 0,
                             suppress: nil, sink: nil, allow_empty: true, &block)
      target = sink.nil? ? default_profiler_sink : sink
      SpinProfiler.assert_no_n_plus_one(
        target,
        threshold: threshold,
        repeated_write_threshold: repeated_write_threshold,
        suppress: suppress,
        allow_empty: allow_empty,
        &block
      )
    end

    private

    def default_profiler_sink
      defined?(profiler_sink) ? profiler_sink : nil
    end
  end
end
