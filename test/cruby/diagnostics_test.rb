require "minitest/autorun"
require "json"
require "open3"
require "stringio"
require "tmpdir"
require "rbconfig"
require_relative "../../lib/spin_profiler"
require_relative "../../lib/spin_profiler/report"
require_relative "../../lib/spin_profiler/cli"
require_relative "../../examples/hosts"

class DiagnosticsTest < Minitest::Test
  N_PLUS_ONE_FIXTURE = File.expand_path("../fixtures/n_plus_one_trace.jsonl", __dir__)
  BATCHED_FIXTURE = File.expand_path("../fixtures/batched_trace.jsonl", __dir__)
  EXE = File.expand_path("../../exe/spin-profiler", __dir__)
  LIB = File.expand_path("../../lib", __dir__)

  class StepClock < SpinProfiler::Clock
    def initialize(step = 1000, start = 0)
      @step = step
      @t = start
    end

    def now_us
      @t += @step
      @t
    end
  end

  class ScriptedClock < SpinProfiler::Clock
    def initialize(times)
      @times = times
      @idx = 0
    end

    def now_us
      val = @times[@idx] || @times.last
      @idx += 1
      val
    end
  end

  class MixinHarness
    include SpinProfiler::Assertions

    attr_accessor :profiler_sink
  end

  def run_cli(*args, stdin: "")
    out = StringIO.new
    err = StringIO.new
    code = SpinProfiler::CLI.run(args, stdout: out, stderr: err, stdin: StringIO.new(stdin))
    [code, out.string, err.string]
  end

  def test_n_plus_one_loop_vs_batched_and_slow_single_query_with_equal_total
    rep = SpinProfiler::Report.from_file(N_PLUS_ONE_FIXTURE)
    diag = rep.diagnostics(n_plus_one_threshold: 3, repeated_write_threshold: 3, slow_query_us: 50_000)

    # 1. N+1 loop (5 * 10ms = 50ms) triggers possible_n_plus_one, NOT slow_query
    assert_equal 1, diag.n_plus_one.length
    n1 = diag.n_plus_one[0]
    assert_equal "/workshops", n1.route
    assert_equal 2, n1.statement
    assert_equal 2, n1.to_h.fetch("statement")
    assert_equal "select", n1.operation
    assert_equal "app/workshops.rb:24", n1.source
    assert_equal 5, n1.count
    assert_equal 0, n1.failed_count
    assert_equal 50_000, n1.total_us
    assert_equal 10_000, n1.max_us
    assert_equal 3, n1.threshold
    assert_includes n1.advice, "batch"

    # 2. Slow single query (1 * 50ms = 50ms) triggers slow_query only, NOT possible_n_plus_one
    assert_equal 1, diag.slow_queries.length
    sq = diag.slow_queries[0]
    assert_equal "/workshops/slow", sq.route
    assert_equal 3, sq.statement
    assert_equal 1, sq.count
    assert_equal 50_000, sq.total_us
    assert_equal 50_000, sq.max_us
    assert_equal 50_000, sq.threshold

    # 3. Repeated writes separated from read N+1; transaction controls excluded
    assert_equal 1, diag.repeated_writes.length
    rw = diag.repeated_writes[0]
    assert_equal "/workshops/bulk", rw.route
    assert_equal 4, rw.statement
    assert_equal "insert", rw.operation
    assert_equal 4, rw.count
    assert_equal 2, diag.transaction_control_count

    # 4. Batched fixture produces zero diagnostics
    batched = SpinProfiler::Report.from_file(BATCHED_FIXTURE).diagnostics
    assert batched.empty?
  end

  def test_threshold_boundaries_exact
    # origin=0; req [10, 200]; q1 [20, 20+49999]; q2 [60000, 60000+50000]
    clock = ScriptedClock.new([0, 10, 20, 50_019, 60_000, 110_000, 120_000])
    sink = SpinProfiler::Collector.new(clock:, run: "b", pid: 1)
    sink.request_start("GET", "/bounds")
    sink.query_start(1, "select", "hit", "app/b.rb:1")
    sink.query_finish(1, "ok") # 49_999us (just below 50_000)
    sink.query_start(1, "select", "hit", "app/b.rb:1")
    sink.query_finish(1, "ok") # 50_000us (exact threshold), count=2 (below n_plus_one=3)
    sink.request_finish(200, "ok")

    d3 = sink.diagnostics(n_plus_one_threshold: 3, slow_query_us: 50_000)
    assert_equal 0, d3.n_plus_one.length
    assert_equal 1, d3.slow_queries.length
    assert_equal 1, d3.slow_queries[0].count
    assert_equal 50_000, d3.slow_queries[0].max_us

    d2 = sink.diagnostics(n_plus_one_threshold: 2, slow_query_us: 50_001)
    assert_equal 1, d2.n_plus_one.length
    assert_equal 2, d2.n_plus_one[0].count
    assert_equal 0, d2.slow_queries.length
  end

  def test_no_cross_request_grouping
    sink = SpinProfiler::Collector.new(clock: StepClock.new(100), run: "xreq", pid: 1)
    3.times do
      sink.request_start("GET", "/items")
      2.times do
        sink.query_start(7, "select", "hit", "app/items.rb:9")
        sink.query_finish(1, "ok")
      end
      sink.request_finish(200, "ok")
    end

    diag = sink.diagnostics(n_plus_one_threshold: 3, slow_query_us: 0)
    assert diag.empty?, "expected no cross-request N+1 grouping"
  end

  def test_failed_and_successful_queries_counted_consistently
    sink = SpinProfiler::Collector.new(clock: StepClock.new(100), run: "fail", pid: 1)
    sink.request_start("GET", "/retry")
    sink.query_start(9, "select", "hit", "app/r.rb:5")
    sink.query_finish(1, "ok")
    sink.query_start(9, "select", "hit", "app/r.rb:5")
    sink.query_finish(-1, "error")
    sink.query_start(9, "select", "hit", "app/r.rb:5")
    sink.query_finish(-1, "error")
    sink.request_finish(500, "error")

    diag = sink.diagnostics(n_plus_one_threshold: 3, slow_query_us: 0)
    assert_equal 1, diag.n_plus_one.length
    n1 = diag.n_plus_one[0]
    assert_equal 3, n1.count
    assert_equal 2, n1.failed_count
    assert_includes n1.to_line, "failed=2"
  end

  def test_overflow_statement_ids_do_not_falsely_group_as_n_plus_one
    sink = SpinProfiler::Collector.new(clock: StepClock.new(1000), run: "ovf", pid: 1)
    sink.request_start("GET", "/many")
    # Statement 0 (Spinoff overflow) and -1 (Sink overflow) must not trigger false N+1
    4.times do
      sink.query_start(0, "select", "miss", "")
      sink.query_finish(1, "ok")
    end
    4.times do
      sink.query_start(-1, "select", "miss", "")
      sink.query_finish(1, "ok")
    end
    sink.request_finish(200, "ok")

    diag = sink.diagnostics(n_plus_one_threshold: 3, slow_query_us: 500)
    assert_equal 0, diag.n_plus_one.length
    assert_equal 1, diag.slow_queries.length
    assert_equal(-1, diag.slow_queries[0].statement)
    assert_nil diag.slow_queries[0].to_h.fetch("statement")
    assert_equal "unavailable", diag.slow_queries[0].source
  end

  def test_min_samples_and_suppression_controls
    sink = SpinProfiler::Collector.new(clock: StepClock.new(100), run: "ctrl", pid: 1)
    2.times do
      sink.request_start("GET", "/noisy")
      3.times do
        sink.query_start(11, "select", "hit", "app/noisy.rb:3")
        sink.query_finish(1, "ok")
      end
      sink.request_finish(200, "ok")
    end
    sink.request_start("GET", "/once")
    3.times do
      sink.query_start(12, "select", "hit", "app/once.rb:7")
      sink.query_finish(1, "ok")
    end
    sink.request_finish(200, "ok")

    # min_samples: 2 keeps /noisy (seen in 2 requests), drops /once (seen in 1)
    d_min = sink.diagnostics(n_plus_one_threshold: 3, slow_query_us: 0, min_samples: 2)
    assert_equal ["/noisy", "/noisy"], d_min.n_plus_one.map(&:route)

    # Suppress by statement, route, source, kind
    d_sup = sink.diagnostics(
      n_plus_one_threshold: 3,
      slow_query_us: 0,
      suppress: ["statement:11", "source:app/once.rb:7"]
    )
    assert d_sup.empty?
    assert_equal 3, d_sup.suppressed_count
  end

  def test_bounded_diagnostic_cardinality
    sink = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "card", pid: 1)
    sink.request_start("GET", "/wide")
    10.times do |i|
      3.times do
        sink.query_start(i + 1, "select", "hit", "app/w.rb:#{i + 1}")
        sink.query_finish(1, "ok")
      end
    end
    sink.request_finish(200, "ok")

    d_grp = sink.diagnostics(n_plus_one_threshold: 3, slow_query_us: 0, max_groups: 4, max_warnings: 10)
    assert_equal 4, d_grp.n_plus_one.length
    assert_operator d_grp.dropped_groups, :>, 0

    d_warn = sink.diagnostics(n_plus_one_threshold: 3, slow_query_us: 0, max_groups: 20, max_warnings: 3)
    assert_equal 3, d_warn.n_plus_one.length
    assert_equal 7, d_warn.dropped_warnings
  end

  def test_source_attribution_opt_in_and_no_fabricated_locations
    root = File.expand_path("../..", __dir__)

    # Disabled by default -> source stays empty, diagnostics reports "unavailable"
    s_off = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "off", pid: 1)
    s_off.request_start("GET", "/a")
    3.times do
      s_off.query_start(1, "select", "hit", "")
      s_off.query_finish(1, "ok")
    end
    s_off.request_finish(200, "ok")
    assert_equal "", s_off.events.find { |e| e.kind == "query.start" }.source
    assert_equal "unavailable", s_off.diagnostics(slow_query_us: 0).n_plus_one[0].source

    # Enabled on CRuby -> project-relative "file:line", never absolute path
    s_on = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "on", pid: 1, capture_source: true, app_root: root)
    s_on.request_start("GET", "/b")
    3.times do
      s_on.query_start(2, "select", "hit", "")
      s_on.query_finish(1, "ok")
    end
    s_on.request_finish(200, "ok")
    src = s_on.events.find { |e| e.kind == "query.start" }.source
    assert_match(%r{\Atest/cruby/diagnostics_test\.rb:\d+\z}, src)
    refute_includes src, root
    assert_equal src, s_on.diagnostics(slow_query_us: 0).n_plus_one[0].source

    # Explicit with_source label takes precedence and cleans up on exception
    s_lbl = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "lbl", pid: 1)
    assert_raises(RuntimeError) do
      SpinProfiler.with_source("app/explicit.rb:42") do
        s_lbl.query_start(3, "select", "hit", "")
        s_lbl.query_finish(1, "ok")
        raise "stop"
      end
    end
    assert_equal "", SpinProfiler.current_source_label
    assert_equal "app/explicit.rb:42", s_lbl.events.find { |e| e.kind == "query.start" }.source

    # Unsafe absolute path in with_source is rejected -> unavailable
    SpinProfiler.with_source("/Users/private/secret.rb:9") do
      assert_equal "", SpinProfiler.current_source_label
    end
  end

  def test_no_secret_canaries_in_diagnostics_or_check_output
    canaries = ["SECRET-CANARY", "alice@example.com", "sk_live_1234567890", "/Users/private/secret.rb"]
    tainted = <<~JSONL
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":10,"method":"GET","route":"/users/alice@example.com/sk_live_1234567890?pw=SECRET-CANARY"}
      {"v":1,"kind":"query.start","run":"r","pid":1,"lane":1,"span":2,"parent":1,"t":20,"operation":"select","statement":5,"cache":"hit","source":"/Users/private/secret.rb:1"}
      {"v":1,"kind":"query.finish","run":"r","pid":1,"lane":1,"span":2,"parent":1,"t":100,"dur":80,"operation":"select","statement":5,"rows":1,"cache":"hit","source":"/Users/private/secret.rb:1","outcome":"ok"}
      {"v":1,"kind":"query.start","run":"r","pid":1,"lane":1,"span":3,"parent":1,"t":110,"operation":"select","statement":5,"cache":"hit","source":"/Users/private/secret.rb:1"}
      {"v":1,"kind":"query.finish","run":"r","pid":1,"lane":1,"span":3,"parent":1,"t":200,"dur":90,"operation":"select","statement":5,"rows":1,"cache":"hit","source":"/Users/private/secret.rb:1","outcome":"ok"}
      {"v":1,"kind":"query.start","run":"r","pid":1,"lane":1,"span":4,"parent":1,"t":210,"operation":"select","statement":5,"cache":"hit","source":"/Users/private/secret.rb:1"}
      {"v":1,"kind":"query.finish","run":"r","pid":1,"lane":1,"span":4,"parent":1,"t":300,"dur":90,"operation":"select","statement":5,"rows":1,"cache":"hit","source":"/Users/private/secret.rb:1","outcome":"ok"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":400,"dur":390,"method":"GET","route":"/users/alice@example.com/sk_live_1234567890?pw=SECRET-CANARY","status":200,"outcome":"ok"}
    JSONL

    code_txt, out_txt, = run_cli("check", "-", stdin: tainted)
    code_json, out_json, = run_cli("check", "--format", "json", "-", stdin: tainted)
    assert_equal 1, code_txt
    assert_equal 1, code_json

    [out_txt, out_json].each do |blob|
      canaries.each { |c| refute_includes blob, c, "leaked #{c}" }
    end
    doc = JSON.parse(out_json)
    assert_equal "/users/:redacted/:redacted", doc["failures"][0]["route"]
    assert_equal "unavailable", doc["failures"][0]["source"]
  end

  def test_assert_queries_and_assert_no_n_plus_one_pass_fail_and_cleanup
    road = MiniRoad.new
    db = MiniDb.new
    sink = SpinProfiler::Collector.new(clock: StepClock.new(100), run: "assert", pid: 1)
    SpinProfiler.attach(sink, road:, db:)

    # Pass + return value preserved + transaction controls excluded from budget
    val = SpinProfiler.assert_queries(sink, max: 2) do
      db.query(90, "begin", "unknown", -1) {}
      db.query(1, "select", "hit", 2) {}
      db.query(2, "select", "hit", 2) {}
      db.query(91, "commit", "unknown", -1) {}
      :done
    end
    assert_equal :done, val

    # Fail with structured result
    err = assert_raises(SpinProfiler::AssertionError) do
      SpinProfiler.assert_queries(sink, max: 2) do
        3.times { db.query(1, "select", "hit", 1) {} }
      end
    end
    assert_equal "fail", err.status
    assert_equal 3, err.result["actual"]
    assert_equal 2, err.result["max"]

    # assert_no_n_plus_one passes across multiple requests when each request is below threshold
    SpinProfiler.assert_no_n_plus_one(sink, threshold: 3) do
      2.times do
        road.request("GET", "/ok", 200) do
          2.times { db.query(1, "select", "hit", 1) {} }
        end
      end
    end

    # assert_no_n_plus_one fails on single-request loop
    n1_err = assert_raises(SpinProfiler::AssertionError) do
      SpinProfiler.assert_no_n_plus_one(sink, threshold: 3) do
        road.request("GET", "/loop", 200) do
          3.times { db.query(2, "select", "hit", 1, "app/loop.rb:5") {} }
        end
      end
    end
    assert_equal "fail", n1_err.status
    assert_equal 1, n1_err.result["diagnostics"].length
    assert_includes n1_err.message, "possible_n_plus_one"

    # Exception inside block propagates and cleans up scope
    assert_raises(ArgumentError) do
      SpinProfiler.assert_queries(sink, max: 1) do
        db.query(1, "select", "hit", 1) {}
        raise ArgumentError, "user error"
      end
    end
    # Verify scope was removed so next assertion sees only its own 1 query
    assert_equal :ok, SpinProfiler.assert_queries(sink, max: 1) {
      db.query(1, "select", "hit", 1) {}
      :ok
    }

    # Mixin works with profiler_sink
    harness = MixinHarness.new
    harness.profiler_sink = sink
    assert_equal :mixed, harness.assert_queries(max: 1) {
      db.query(1, "select", "hit", 1) {}
      :mixed
    }
    assert_equal :clean, harness.assert_no_n_plus_one {
      db.query(1, "select", "hit", 1) {}
      :clean
    }
  end

  def test_assertions_distinguish_disabled_missing_and_truncated_captures
    # 1. Disabled (nil sink)
    e_dis = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_queries(nil, max: 3) { "work" }
    end
    assert_equal "disabled", e_dis.status

    e_dis2 = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_no_n_plus_one(nil) { "work" }
    end
    assert_equal "disabled", e_dis2.status

    # 2. Missing (never attached & no events)
    unattached = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "un", pid: 1)
    e_miss = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_queries(unattached, max: 3) { "no db" }
    end
    assert_equal "missing", e_miss.status

    # Missing when detached
    road = MiniRoad.new
    detached = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "det", pid: 1)
    SpinProfiler.attach(detached, road:)
    SpinProfiler.detach(detached, road:)
    e_det = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_no_n_plus_one(detached) { "after detach" }
    end
    assert_equal "missing", e_det.status

    # 3. Truncated (capacity 0 or ring dropped during scope or span cap hit)
    zero_cap = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "z", pid: 1, capacity: 0)
    zero_cap.mark_attached
    e_zero = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_queries(zero_cap, max: 3) {}
    end
    assert_equal "truncated", e_zero.status

    tiny = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "tiny", pid: 1, capacity: 2)
    tiny.mark_attached
    e_drop = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_queries(tiny, max: 10) do
        2.times do
          tiny.query_start(1, "select", "hit", "")
          tiny.query_finish(1, "ok")
        end
      end
    end
    assert_equal "truncated", e_drop.status

    span_cap = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "sc", pid: 1, max_spans_per_request: 1)
    span_cap.mark_attached
    e_span = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_no_n_plus_one(span_cap) do
        span_cap.request_start("GET", "/cap")
        2.times do
          span_cap.query_start(1, "select", "hit", "")
          span_cap.query_finish(1, "ok")
        end
        span_cap.request_finish(200, "ok")
      end
    end
    assert_equal "truncated", e_span.status
  end

  def test_assertion_scopes_catch_partial_standalone_straddling_and_orphan_spans_while_allowing_nesting
    # 1. Unclosed standalone query inside scope raises CaptureError("truncated")
    s1 = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "partial-q", pid: 1)
    s1.mark_attached
    err_q = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_queries(s1, max: 5) { s1.query_start(1, "select", "hit", "") }
    end
    assert_equal "truncated", err_q.status
    s1.close_open

    # 2. Unclosed standalone transaction inside scope raises CaptureError("truncated")
    s2 = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "partial-tx", pid: 1)
    s2.mark_attached
    err_tx = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_queries(s2, max: 5) do
        s2.transaction_start(1, "")
        s2.query_start(1, "select", "hit", "")
        s2.query_finish(1, "ok")
      end
    end
    assert_equal "truncated", err_tx.status
    s2.close_open

    # 3. Span started before scope and finished inside scope raises CaptureError("truncated")
    s3 = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "straddle", pid: 1)
    s3.mark_attached
    s3.query_start(1, "select", "hit", "")
    err_straddle = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_queries(s3, max: 5) { s3.query_finish(1, "ok") }
    end
    assert_equal "truncated", err_straddle.status

    # 4. Orphan finish inside scope raises CaptureError("truncated")
    s4 = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "orphan", pid: 1)
    s4.mark_attached
    err_orphan = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_queries(s4, max: 5) { s4.query_finish(1, "ok") }
    end
    assert_equal "truncated", err_orphan.status

    # 5. Nested scopes and scopes inside an outer open request work cleanly when spans are balanced
    s5 = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "nested", pid: 1)
    s5.mark_attached
    s5.request_start("GET", "/outer")
    val = SpinProfiler.assert_queries(s5, max: 2) do
      s5.query_start(1, "select", "hit", "")
      s5.query_finish(1, "ok")
      SpinProfiler.assert_queries(s5, max: 1) do
        s5.query_start(2, "select", "hit", "")
        s5.query_finish(1, "ok")
        :inner_ok
      end
    end
    s5.request_finish(200, "ok")
    assert_equal :inner_ok, val
  end

  def test_assert_query_growth_pass_fail_intermediate_decreases_allowance_and_controls
    road = MiniRoad.new
    db = MiniDb.new
    sink = SpinProfiler::Collector.new(clock: StepClock.new(100), run: "growth", pid: 1)
    SpinProfiler.attach(sink, road:, db:)

    # 1. Batched 2/2/2 passes and returns final block value; block runs once per size in ascending order.
    seen_sizes = []
    val = SpinProfiler.assert_query_growth(sink, sizes: [1, 10, 100]) do |n|
      seen_sizes << n
      road.request("GET", "/users", 200) do
        db.query(90, "begin", "unknown", -1) {}
        db.query(1, "select", "hit", n) {}
        db.query(2, "select", "hit", n) {}
        db.query(91, "commit", "unknown", -1) {}
      end
      "done-#{n}"
    end
    assert_equal [1, 10, 100], seen_sizes
    assert_equal "done-100", val

    # 2. N+1 loop 2/11/101 fails with complete series and offending sizes.
    err = assert_raises(SpinProfiler::AssertionError) do
      SpinProfiler.assert_query_growth(sink, sizes: [1, 10, 100]) do |n|
        road.request("GET", "/users", 200) do
          db.query(1, "select", "hit", n) {}
          n.times { db.query(2, "select", "hit", 1) {} }
        end
      end
    end
    assert_equal "fail", err.status
    assert_equal "assert_query_growth", err.result["check"]
    assert_equal [1, 10, 100], err.result["sizes"]
    assert_equal [2, 11, 101], err.result["counts"]
    assert_equal 2, err.result["baseline"]
    assert_equal 0, err.result["max_increase"]
    assert_equal 2, err.result["limit"]
    assert_equal [10, 100], err.result["offending_sizes"]

    # 3. Intermediate spike 2/8/2 collects full series and catches offending intermediate size [10].
    spike_err = assert_raises(SpinProfiler::AssertionError) do
      SpinProfiler.assert_query_growth(sink, sizes: [1, 10, 100]) do |n|
        count = n == 10 ? 8 : 2
        count.times { db.query(1, "select", "hit", 1) {} }
      end
    end
    assert_equal [2, 8, 2], spike_err.result["counts"]
    assert_equal [10], spike_err.result["offending_sizes"]

    # 4. Decreases (5/3/2) pass; equality at allowance (2/4/4, max_increase: 2) passes; 2/4/5 fails.
    SpinProfiler.assert_query_growth(sink, sizes: [1, 10, 100]) do |n|
      count = { 1 => 5, 10 => 3, 100 => 2 }.fetch(n)
      count.times { db.query(1, "select", "hit", 1) {} }
    end

    SpinProfiler.assert_query_growth(sink, sizes: [1, 10, 100], max_increase: 2) do |n|
      count = n == 1 ? 2 : 4
      count.times { db.query(1, "select", "hit", 1) {} }
    end

    over_err = assert_raises(SpinProfiler::AssertionError) do
      SpinProfiler.assert_query_growth(sink, sizes: [1, 10, 100], max_increase: 2) do |n|
        count = { 1 => 2, 10 => 4, 100 => 5 }.fetch(n)
        count.times { db.query(1, "select", "hit", 1) {} }
      end
    end
    assert_equal [100], over_err.result["offending_sizes"]

    # 5. Completed zero-query request is valid (0/0/0), and standalone + request queries count once each.
    zero_val = SpinProfiler.assert_query_growth(sink, sizes: [1, 10]) do |_n|
      road.request("GET", "/health", 200) {}
      :zero_ok
    end
    assert_equal :zero_ok, zero_val

    SpinProfiler.assert_query_growth(sink, sizes: [1, 10]) do |_n|
      db.query(1, "select", "hit", 1) {}
      road.request("GET", "/mix", 200) { db.query(2, "select", "hit", 1) {} }
    end

    # 6. Exception propagates unchanged, cleans up scope, and an immediate second assertion passes.
    assert_raises(RuntimeError) do
      SpinProfiler.assert_query_growth(sink, sizes: [1, 10]) do |n|
        db.query(1, "select", "hit", 1) {}
        raise "boom at #{n}" if n == 10
      end
    end
    rec_val = SpinProfiler.assert_query_growth(sink, sizes: [1, 10]) do |_n|
      db.query(1, "select", "hit", 1) {}
      :recovered
    end
    assert_equal :recovered, rec_val

    # 7. Mixin helper works with profiler_sink and explicit sink:.
    harness = MixinHarness.new
    harness.profiler_sink = sink
    mix_val = harness.assert_query_growth(sizes: [1, 5]) do |_n|
      db.query(1, "select", "hit", 1) {}
      :mix_ok
    end
    assert_equal :mix_ok, mix_val
  end

  def test_assert_query_growth_validates_options_before_yielding_and_enforces_capture_integrity
    sink = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "gval", pid: 1)
    sink.mark_attached

    # Invalid options raise ArgumentError without ever yielding.
    [
      [[], 0],
      [[1], 0],
      [[1, 1], 0],
      [[10, 5], 0],
      [[0, 5], 0],
      [[-1, 5], 0],
      [[1, 2.5], 0],
      ["1,10", 0],
      [[1, 10], -1],
      [[1, 10], 1.5],
      [[1, 10], "0"]
    ].each do |sizes, max_increase|
      yielded = false
      assert_raises(ArgumentError, "expected ArgumentError for sizes=#{sizes.inspect}, max_increase=#{max_increase.inspect}") do
        SpinProfiler.assert_query_growth(sink, sizes:, max_increase:) { yielded = true }
      end
      refute yielded
    end

    assert_raises(ArgumentError) { SpinProfiler.assert_query_growth(sink, sizes: [1, 10]) }

    # Disabled (nil sink) raises CaptureError without yielding.
    yielded = false
    e_dis = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_query_growth(nil, sizes: [1, 10]) { yielded = true }
    end
    assert_equal "disabled", e_dis.status
    refute yielded

    # No measurements (attached sink, empty block) raises CaptureError("missing").
    e_empty = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_query_growth(sink, sizes: [1, 10]) { |n| n }
    end
    assert_equal "missing", e_empty.status

    # Detached sink raises CaptureError("missing").
    detached = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "gdet", pid: 1)
    detached.mark_attached
    detached.mark_detached
    e_det = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_query_growth(detached, sizes: [1, 10]) do |_n|
        detached.query_start(1, "select", "hit", "")
        detached.query_finish(1, "ok")
      end
    end
    assert_equal "missing", e_det.status

    # Incomplete span inside measurement raises CaptureError("truncated").
    e_inc = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_query_growth(sink, sizes: [1, 10]) { |_n| sink.query_start(1, "select", "hit", "") }
    end
    assert_equal "truncated", e_inc.status
    sink.close_open

    # Dropped events during measurement raises CaptureError("truncated").
    tiny = SpinProfiler::Collector.new(clock: StepClock.new(10), run: "gtiny", pid: 1, capacity: 2)
    tiny.mark_attached
    e_drop = assert_raises(SpinProfiler::CaptureError) do
      SpinProfiler.assert_query_growth(tiny, sizes: [1, 10]) do |_n|
        2.times do
          tiny.query_start(1, "select", "hit", "")
          tiny.query_finish(1, "ok")
        end
      end
    end
    assert_equal "truncated", e_drop.status
  end

  def test_assertions_isolate_concurrent_threads
    sink = SpinProfiler::Collector.new(run: "thr", pid: 1)
    sink.mark_attached
    entered = Queue.new
    release = Queue.new

    t_other = Thread.new do
      entered << true
      release.pop
      5.times do
        sink.query_start(1, "select", "hit", "")
        sink.query_finish(1, "ok")
      end
    end

    entered.pop
    SpinProfiler.assert_queries(sink, max: 1) do
      sink.query_start(2, "select", "hit", "")
      release << true
      t_other.join
      sink.query_finish(1, "ok")
    end
  end

  def test_cli_check_exit_codes_and_advisory_timing_default
    # 1. Clean batched trace passes (exit 0)
    code, out, err = run_cli("check", "--max-queries", "3", BATCHED_FIXTURE)
    assert_equal 0, code, err
    assert_includes out, "status=pass"

    # 2. N+1 trace fails deterministically (exit 1); slow_query and repeated_write are advisory
    code, out, err = run_cli("check", "--format", "json", N_PLUS_ONE_FIXTURE)
    assert_equal 1, code, err
    doc = JSON.parse(out)
    assert_equal 1, doc["check_version"]
    assert_equal "fail", doc["status"]
    assert_equal ["possible_n_plus_one"], doc["failures"].map { |f| f["kind"] }
    assert_equal %w[repeated_write slow_query], doc["advisory"].map { |a| a["kind"] }.sort

    # 3. With N+1 disabled, slow_query + repeated_write are advisory ONLY -> exit 0!
    code, out, err = run_cli("check", "--format", "json", "--n-plus-one", "0", N_PLUS_ONE_FIXTURE)
    assert_equal 0, code, err
    doc_adv = JSON.parse(out)
    assert_equal "pass", doc_adv["status"]
    assert_equal 0, doc_adv["summary"]["failure_count"]
    assert_equal 2, doc_adv["summary"]["advisory_count"]

    # 4. --fail-on-slow promotes slow_query to exit 1
    code, out, = run_cli("check", "--format", "json", "--n-plus-one", "0", "--fail-on-slow", N_PLUS_ONE_FIXTURE)
    assert_equal 1, code
    assert_equal ["slow_query"], JSON.parse(out)["failures"].map { |f| f["kind"] }

    # 5. --max-queries deterministic budget fails even when N+1 is disabled (and excludes tx controls!)
    # In N_PLUS_ONE_FIXTURE: /workshops has 6 queries, /workshops/slow has 1, /workshops/bulk has 4 (tx controls excluded)
    code, out, = run_cli("check", "--format", "json", "--n-plus-one", "0", "--max-queries", "5", N_PLUS_ONE_FIXTURE)
    assert_equal 1, code
    budget_fails = JSON.parse(out)["failures"]
    assert_equal 1, budget_fails.length
    assert_equal "/workshops", budget_fails[0]["route"]
    assert_equal 6, budget_fails[0]["actual"]

    # 6. Empty/missing capture exits 2
    code, out, = run_cli("check", "--format", "json", "-", stdin: "# comment only\n")
    assert_equal 2, code
    assert_equal "missing", JSON.parse(out)["status"]

    # 7. Incomplete/truncated capture exits 3 unless --allow-incomplete
    incomplete = '{"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":10,"method":"GET","route":"/cut"}' + "\n"
    code, out, = run_cli("check", "--format", "json", "-", stdin: incomplete)
    assert_equal 3, code
    assert_equal "truncated", JSON.parse(out)["status"]

    code_ok, out_ok, = run_cli("check", "--format", "json", "--allow-incomplete", "-", stdin: incomplete)
    assert_equal 0, code_ok
    assert_equal "pass", JSON.parse(out_ok)["status"]
  end

  def test_shared_app_query_count_excludes_transaction_controls
    assert_equal 0, SpinProfiler::QuerySample.app_count([])

    samples = [
      SpinProfiler::QuerySample.new(90, "begin", "", 10, "ok"),
      SpinProfiler::QuerySample.new(1, "select", "app/a.rb:1", 20, "ok"),
      SpinProfiler::QuerySample.new(91, "savepoint", "", 10, "ok"),
      SpinProfiler::QuerySample.new(2, "insert", "app/a.rb:2", 30, "ok"),
      SpinProfiler::QuerySample.new(3, "update", "app/a.rb:3", 30, "ok"),
      SpinProfiler::QuerySample.new(4, "delete", "app/a.rb:4", 30, "ok"),
      SpinProfiler::QuerySample.new(92, "rollback", "", 10, "ok"),
      SpinProfiler::QuerySample.new(93, "commit", "", 10, "ok")
    ]
    assert_equal 4, SpinProfiler::QuerySample.app_count(samples)

    rep = SpinProfiler::Report.from_file(N_PLUS_ONE_FIXTURE)
    bulk = rep.requests.find { |r| r.route == "/workshops/bulk" }
    assert_equal 6, bulk.query_count
    assert_equal 4, bulk.app_query_count
  end

  def test_cli_check_route_max_queries_overrides_and_validation
    # In N_PLUS_ONE_FIXTURE:
    # GET /workshops => 6 queries, GET /workshops/slow => 1, POST /workshops/bulk => 4 (tx controls excluded)

    # 1. Exact route override looser than global passes at equality (6 == 6), while fallback checks others
    code, out, err = run_cli(
      "check", "--format", "json", "--n-plus-one", "0",
      "--max-queries", "4",
      "--route-max-queries", "GET /workshops=6",
      N_PLUS_ONE_FIXTURE
    )
    assert_equal 0, code, err
    doc = JSON.parse(out)
    assert_equal "pass", doc["status"]
    assert_equal({ "GET /workshops" => 6 }, doc["thresholds"]["route_max_queries"])

    # 2. Global fallback catches unmatched route while override allows /workshops
    code, out, err = run_cli(
      "check", "--format", "json", "--n-plus-one", "0",
      "--max-queries", "3",
      "--route-max-queries", "GET /workshops=6",
      N_PLUS_ONE_FIXTURE
    )
    assert_equal 1, code, err
    fails = JSON.parse(out)["failures"]
    assert_equal 1, fails.length
    assert_equal "POST", fails[0]["method"]
    assert_equal "/workshops/bulk", fails[0]["route"]
    assert_equal 4, fails[0]["actual"]
    assert_equal 3, fails[0]["max"]

    # 3. Stricter per-route override without global limit only checks matching method + route
    code, out, err = run_cli(
      "check", "--format", "json", "--n-plus-one", "0",
      "--route-max-queries", "GET /workshops=5",
      "--route-max-queries", "GET /workshops/bulk=0", # wrong method (fixture is POST) -> does not match
      N_PLUS_ONE_FIXTURE
    )
    assert_equal 1, code, err
    fails = JSON.parse(out)["failures"]
    assert_equal 1, fails.length
    assert_equal "/workshops", fails[0]["route"]
    assert_equal 5, fails[0]["max"]

    # 4. Zero budget passes when 0 queries ran (including tx-control-only) and fails on 1 query
    zero_jsonl = <<~JSONL
      {"v":1,"kind":"request.start","run":"z","pid":1,"lane":1,"span":1,"parent":0,"t":10,"method":"GET","route":"/health"}
      {"v":1,"kind":"request.finish","run":"z","pid":1,"lane":1,"span":1,"parent":0,"t":20,"dur":10,"method":"GET","route":"/health","status":200,"outcome":"ok"}
    JSONL
    code, _, err = run_cli("check", "--route-max-queries", "GET /health=0", "-", stdin: zero_jsonl)
    assert_equal 0, code, err

    code, out, = run_cli(
      "check", "--format", "json", "--n-plus-one", "0",
      "--route-max-queries", "GET /workshops/slow=0",
      N_PLUS_ONE_FIXTURE
    )
    assert_equal 1, code
    assert_equal 0, JSON.parse(out)["failures"][0]["max"]
    assert_equal 1, JSON.parse(out)["failures"][0]["actual"]

    # 5. Repeatable override for same route: last wins
    code, _, err = run_cli(
      "check", "--n-plus-one", "0",
      "--route-max-queries", "GET /workshops=2",
      "--route-max-queries", "GET /workshops=6",
      N_PLUS_ONE_FIXTURE
    )
    assert_equal 0, code, err

    # 6. Invalid --route-max-queries inputs all exit 2
    [
      "GET /users",
      "GET /users=",
      "GET /users=-1",
      "GET /users=abc",
      "GET /users=1.5",
      "/users=5",
      "GET=5",
      "GET /users /extra=5",
      "NOPE /users=5",
      "GET /users?a=1=5",
      "GET /users?token=private-value=5"
    ].each do |bad|
      code, _, err = run_cli("check", "--route-max-queries", bad, BATCHED_FIXTURE)
      assert_equal 2, code, "expected exit 2 for #{bad.inspect}"
      assert_includes err, "invalid --route-max-queries"
      refute_includes err, "private-value"
    end
  end

  def test_installed_executable_check_subprocess
    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{LIB}", EXE, "check", "--max-queries", "3", BATCHED_FIXTURE)
    assert status.success?, err
    assert_includes out, "status=pass"

    out_fail, _, status_fail = Open3.capture3(RbConfig.ruby, "-I#{LIB}", EXE, "check", "--format", "json", N_PLUS_ONE_FIXTURE)
    assert_equal 1, status_fail.exitstatus
    assert_equal "fail", JSON.parse(out_fail)["status"]
  end
end
