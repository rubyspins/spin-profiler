require "minitest/autorun"
require "json"
require "stringio"
require_relative "../../lib/spin_profiler/cli"

class SummaryTest < Minitest::Test
  DESK_FIXTURE = File.expand_path("../fixtures/desk_trace.jsonl", __dir__)
  N_PLUS_ONE_FIXTURE = File.expand_path("../fixtures/n_plus_one_trace.jsonl", __dir__)
  BATCHED_FIXTURE = File.expand_path("../fixtures/batched_trace.jsonl", __dir__)

  def run_cli(*args, stdin: "")
    out = StringIO.new
    err = StringIO.new
    code = SpinProfiler::CLI.run(args, stdout: out, stderr: err, stdin: StringIO.new(stdin))
    [code, out.string, err.string]
  end

  def request_jsonl(span:, method:, route:, elapsed_us:, queries: [], start_t: 100)
    lines = [
      JSON.generate(
        "v" => 1, "kind" => "request.start", "run" => "sum", "pid" => 1, "lane" => 1,
        "span" => span, "parent" => 0, "t" => start_t, "method" => method, "route" => route
      )
    ]
    next_span = span + 1
    q_t = start_t + 10
    queries.each do |op|
      lines << JSON.generate(
        "v" => 1, "kind" => "query.start", "run" => "sum", "pid" => 1, "lane" => 1,
        "span" => next_span, "parent" => span, "t" => q_t, "operation" => op,
        "statement" => 1, "cache" => "hit"
      )
      lines << JSON.generate(
        "v" => 1, "kind" => "query.finish", "run" => "sum", "pid" => 1, "lane" => 1,
        "span" => next_span, "parent" => span, "t" => q_t + 10, "dur" => 10,
        "operation" => op, "statement" => 1, "rows" => 1, "cache" => "hit", "outcome" => "ok"
      )
      next_span += 1
      q_t += 20
    end
    lines << JSON.generate(
      "v" => 1, "kind" => "request.finish", "run" => "sum", "pid" => 1, "lane" => 1,
      "span" => span, "parent" => 0, "t" => start_t + elapsed_us, "dur" => elapsed_us,
      "method" => method, "route" => route, "status" => 200, "outcome" => "ok"
    )
    lines.join("\n") + "\n"
  end

  def test_summary_text_and_json_on_n_plus_one_fixture
    code, out, err = run_cli("summary", N_PLUS_ONE_FIXTURE)
    assert_equal 0, code, err
    assert_includes out, "METHOD"
    assert_includes out, "MAX QUERIES"
    assert_includes out, "/workshops"
    assert_includes out, "51900us"
    assert_includes out, "[spin-profiler] summary: routes=3 requests=3 incomplete=0 dropped=0"
    refute_includes out, "warning:"

    code, out_json, err = run_cli("summary", "--format", "json", N_PLUS_ONE_FIXTURE)
    assert_equal 0, code, err
    doc = JSON.parse(out_json)
    assert_equal 1, doc["summary_version"]
    assert_equal 1, doc["event_schema"]
    assert_equal 3, doc["totals"]["routes"]
    assert_equal 3, doc["totals"]["complete_requests"]
    assert_equal 0, doc["totals"]["incomplete_requests"]
    assert_equal 0, doc["totals"]["dropped_total"]

    # Sorted by p95 desc, then max_queries desc
    assert_equal ["/workshops", "/workshops/slow", "/workshops/bulk"], doc["routes"].map { |r| r["route"] }
    assert_equal 6, doc["routes"][0]["max_queries"]
    assert_equal 1, doc["routes"][1]["max_queries"]
    # POST /workshops/bulk has 4 inserts + 2 tx controls (begin/commit excluded)
    assert_equal 4, doc["routes"][2]["max_queries"]
  end

  def test_summary_small_samples_median_and_p95
    # 1 sample: median == p95 == elapsed
    one = request_jsonl(span: 1, method: "GET", route: "/one", elapsed_us: 400, queries: ["select"])
    code, out, err = run_cli("summary", "--format", "json", "-", stdin: one)
    assert_equal 0, code, err
    r1 = JSON.parse(out)["routes"][0]
    assert_equal 1, r1["requests"]
    assert_equal 400, r1["median_us"]
    assert_equal 400, r1["p95_us"]
    assert_equal 1, r1["max_queries"]

    # 2 samples: median is average of middle two, p95 is the 2nd (max)
    two = request_jsonl(span: 1, method: "GET", route: "/two", elapsed_us: 100, start_t: 10) +
          request_jsonl(span: 10, method: "GET", route: "/two", elapsed_us: 300, start_t: 500)
    code, out, err = run_cli("summary", "--format", "json", "-", stdin: two)
    assert_equal 0, code, err
    r2 = JSON.parse(out)["routes"][0]
    assert_equal 2, r2["requests"]
    assert_equal 200, r2["median_us"]
    assert_equal 300, r2["p95_us"]
    assert_equal 0, r2["max_queries"]

    # 20 samples: latencies 100..2000 step 100 -> median=(1000+1100)/2=1050, p95=19th=1900
    twenty = (1..20).map do |idx|
      request_jsonl(span: idx * 10, method: "GET", route: "/twenty", elapsed_us: idx * 100, start_t: idx * 10_000)
    end.join
    code, out, err = run_cli("summary", "--format", "json", "-", stdin: twenty)
    assert_equal 0, code, err
    r20 = JSON.parse(out)["routes"][0]
    assert_equal 20, r20["requests"]
    assert_equal 1050, r20["median_us"]
    assert_equal 1900, r20["p95_us"]
  end

  def test_summary_zero_queries_and_tx_controls_only
    jsonl = request_jsonl(span: 1, method: "GET", route: "/health", elapsed_us: 50, queries: []) +
            request_jsonl(span: 10, method: "POST", route: "/ping", elapsed_us: 80, queries: %w[begin commit], start_t: 200)
    code, out, err = run_cli("summary", "--format", "json", "-", stdin: jsonl)
    assert_equal 0, code, err
    routes = JSON.parse(out)["routes"]
    assert_equal 2, routes.length
    assert_equal 0, routes[0]["max_queries"]
    assert_equal 0, routes[1]["max_queries"]
  end

  def test_summary_separates_different_methods_on_same_route
    jsonl = request_jsonl(span: 1, method: "GET", route: "/users", elapsed_us: 300, queries: ["select"], start_t: 10) +
            request_jsonl(span: 10, method: "POST", route: "/users", elapsed_us: 500, queries: %w[select insert], start_t: 1000)
    code, out, err = run_cli("summary", "--format", "json", "-", stdin: jsonl)
    assert_equal 0, code, err
    routes = JSON.parse(out)["routes"]
    assert_equal [["POST", "/users", 2], ["GET", "/users", 1]],
      routes.map { |r| [r["method"], r["route"], r["max_queries"]] }
  end

  def test_summary_excludes_incomplete_requests_and_flags_drops
    jsonl = request_jsonl(span: 1, method: "GET", route: "/users", elapsed_us: 200, queries: ["select"], start_t: 10) +
            '{"v":1,"kind":"request.start","run":"sum","pid":1,"lane":2,"span":2,"parent":0,"t":500,"method":"GET","route":"/users"}' + "\n"
    code, out, err = run_cli("summary", "--format", "json", "-", stdin: jsonl)
    assert_equal 0, code, err
    doc = JSON.parse(out)
    assert_equal 2, doc["totals"]["requests"]
    assert_equal 1, doc["totals"]["complete_requests"]
    assert_equal 1, doc["totals"]["incomplete_requests"]
    assert_equal 1, doc["totals"]["incomplete_count"]
    assert_equal 1, doc["routes"][0]["requests"]

    code_txt, out_txt, = run_cli("summary", "-", stdin: jsonl)
    assert_equal 0, code_txt
    assert_includes out_txt, "incomplete=1"
    assert_includes out_txt, "warning: capture has incomplete=1"

    # Dropped events via --max-bytes
    code_drop, out_drop, = run_cli("summary", "--format", "json", "--max-bytes", "500", DESK_FIXTURE)
    assert_equal 0, code_drop
    assert_operator JSON.parse(out_drop)["totals"]["dropped_total"], :>, 0
  end

  def test_summary_empty_and_sanitized_routes_and_usage_errors
    code, out, err = run_cli("summary", "--format", "json", "-", stdin: "")
    assert_equal 0, code, err
    doc = JSON.parse(out)
    assert_equal 0, doc["totals"]["routes"]
    assert_equal [], doc["routes"]

    tainted = request_jsonl(span: 1, method: "GET", route: "/users/alice@example.com?token=SECRET", elapsed_us: 100)
    code, out, = run_cli("summary", "--format", "json", "-", stdin: tainted)
    assert_equal 0, code
    refute_includes out, "SECRET"
    assert_equal "/users/:redacted", JSON.parse(out)["routes"][0]["route"]

    code, _, err = run_cli("summary", "--format", "xml", DESK_FIXTURE)
    assert_equal 2, code
    assert_includes err, "unsupported format"

    code, _, err = run_cli("summary", "--max-bytes", "0", DESK_FIXTURE)
    assert_equal 2, code
    assert_includes err, "--max-bytes must be positive"

    code, _, err = run_cli("summary", "/nonexistent/file.jsonl")
    assert_equal 2, code
    assert_includes err, "cannot read capture"
  end

  def test_parse_route_spec_validates_exact_method_and_sanitized_route
    assert_equal ["GET", "/users"], SpinProfiler::RouteSummary.parse_route_spec("GET /users")
    assert_equal ["POST", "/users/:id(int)"], SpinProfiler::RouteSummary.parse_route_spec("  POST   /users/:id(int) ")
    assert_equal ["OTHER", "(unmatched)"], SpinProfiler::RouteSummary.parse_route_spec("OTHER (unmatched)")

    [
      nil,
      "",
      "GET",
      "/users",
      "get /users",
      "NOPE /users",
      "GET /users /extra",
      "GET /users?a=1",
      "GET /users/alice@example.com",
      "GET https://example.com/users",
      "GET /users\nPOST /other"
    ].each do |bad|
      assert_nil SpinProfiler::RouteSummary.parse_route_spec(bad), "expected nil for #{bad.inspect}"
    end
  end
end
