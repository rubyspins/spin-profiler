require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require_relative "../../lib/spin_profiler/cli"

class DiffTest < Minitest::Test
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
        "v" => 1, "kind" => "request.start", "run" => "diff", "pid" => 1, "lane" => 1,
        "span" => span, "parent" => 0, "t" => start_t, "method" => method, "route" => route
      )
    ]
    next_span = span + 1
    q_t = start_t + 10
    queries.each_with_index do |op, idx|
      lines << JSON.generate(
        "v" => 1, "kind" => "query.start", "run" => "diff", "pid" => 1, "lane" => 1,
        "span" => next_span, "parent" => span, "t" => q_t, "operation" => op,
        "statement" => idx + 1, "cache" => "hit"
      )
      lines << JSON.generate(
        "v" => 1, "kind" => "query.finish", "run" => "diff", "pid" => 1, "lane" => 1,
        "span" => next_span, "parent" => span, "t" => q_t + 10, "dur" => 10,
        "operation" => op, "statement" => idx + 1, "rows" => 1, "cache" => "hit", "outcome" => "ok"
      )
      next_span += 1
      q_t += 20
    end
    lines << JSON.generate(
      "v" => 1, "kind" => "request.finish", "run" => "diff", "pid" => 1, "lane" => 1,
      "span" => span, "parent" => 0, "t" => start_t + elapsed_us, "dur" => elapsed_us,
      "method" => method, "route" => route, "status" => 200, "outcome" => "ok"
    )
    lines.join("\n") + "\n"
  end

  def with_captures(before_text, after_text)
    Dir.mktmpdir("spin-profiler-diff-") do |dir|
      before_path = File.join(dir, "before.jsonl")
      after_path = File.join(dir, "after.jsonl")
      File.write(before_path, before_text)
      File.write(after_path, after_text)
      yield before_path, after_path
    end
  end

  def test_diff_fixtures_improvement_and_missing_routes
    code, out, err = run_cli("diff", N_PLUS_ONE_FIXTURE, BATCHED_FIXTURE)
    assert_equal 0, code, err
    refute_includes out, "no shared routes"
    assert_includes out, "improved"
    assert_includes out, "missing"
    assert_includes out, "6 -> 2 (-4)"
    assert_includes out, "status=pass compared=1 regressed=0 improved=1 unchanged=0 added=0 missing=2"

    code, out_json, err = run_cli("diff", "--format", "json", N_PLUS_ONE_FIXTURE, BATCHED_FIXTURE)
    assert_equal 0, code, err
    doc = JSON.parse(out_json)
    assert_equal 1, doc["diff_version"]
    assert_equal "pass", doc["status"]
    assert_equal 0, doc["exit_code"]
    assert_equal 1, doc["summary"]["improved"]
    assert_equal 2, doc["summary"]["missing"]
    assert_equal [], doc["warnings"]
    assert_equal [], doc["regressions"]

    workshops = doc["routes"].find { |r| r["route"] == "/workshops" }
    assert_equal "improved", workshops["status"]
    assert_equal 6, workshops["before"]["max_queries"]
    assert_equal 2, workshops["after"]["max_queries"]
    assert_equal(-4, workshops["delta"]["max_queries"])
  end

  def test_diff_query_increase_within_global_budget_fails_ci_gate
    # A rise from 3 to 7 queries passes --max-queries 10, passes advisory diff,
    # and fails diff --fail-on-query-increase.
    before = request_jsonl(span: 1, method: "GET", route: "/users", elapsed_us: 1000, queries: %w[select select select])
    after = request_jsonl(span: 1, method: "GET", route: "/users", elapsed_us: 1200, queries: Array.new(7, "select"))

    with_captures(before, after) do |before_path, after_path|
      check_code, _, check_err = run_cli("check", "--n-plus-one", "0", "--max-queries", "10", after_path)
      assert_equal 0, check_code, check_err

      code, out, err = run_cli("diff", before_path, after_path)
      assert_equal 0, code, err
      assert_includes out, "regressed"
      assert_includes out, "3 -> 7 (+4)"
      assert_includes out, "status=pass"

      fail_code, fail_out, fail_err = run_cli("diff", "--fail-on-query-increase", before_path, after_path)
      assert_equal 1, fail_code, fail_err
      assert_includes fail_out, "FAIL query_increase GET /users before=3 after=7 (+4)"
      assert_includes fail_out, "status=fail"

      json_code, json_out, = run_cli("diff", "--format", "json", "--fail-on-query-increase", before_path, after_path)
      assert_equal 1, json_code
      doc = JSON.parse(json_out)
      assert_equal "fail", doc["status"]
      assert_equal true, doc["fail_on_query_increase"]
      assert_equal 1, doc["regressions"].length
      assert_equal 4, doc["regressions"][0]["delta"]["max_queries"]
    end
  end

  def test_unequal_samples_use_per_capture_latency_and_per_request_query_maximum
    single = request_jsonl(span: 1, method: "GET", route: "/users", elapsed_us: 100, queries: ["select"])
    many = Array.new(100) do |i|
      request_jsonl(span: 1 + i * 3, method: "GET", route: "/users", start_t: i * 1000,
        elapsed_us: 200 + i * 2, queries: ["select"])
    end.join
    args = %w[diff --format json --fail-on-query-increase]

    with_captures(single, many) do |small, large|
      code, out, err = run_cli(*args, small, large)
      assert_equal 0, code, err
      row = JSON.parse(out).fetch("routes").first
      assert_equal "unchanged", row["status"]
      assert_equal({ "requests" => 99, "median_us" => 199, "p95_us" => 288, "max_queries" => 0 }, row["delta"])

      # A single expensive request matters even when the other 100 are unchanged.
      File.open(large, "a") do |file|
        file.write(request_jsonl(span: 301, method: "GET", route: "/users", start_t: 100_000,
          elapsed_us: 500, queries: %w[select select]))
      end
      code, out, = run_cli(*args, small, large)
      assert_equal 1, code
      assert_equal 1, JSON.parse(out)["regressions"].first["delta"]["max_queries"]

      code, out, = run_cli(*args, large, small)
      assert_equal 0, code
      assert_equal "improved", JSON.parse(out)["routes"].first["status"]
    end
  end

  def test_diff_ties_gains_added_missing_and_advisory_latency
    before = request_jsonl(span: 1, method: "GET", route: "/tie", elapsed_us: 100, queries: %w[begin select select commit], start_t: 10) +
             request_jsonl(span: 20, method: "GET", route: "/gain", elapsed_us: 800, queries: %w[select select select], start_t: 500) +
             request_jsonl(span: 40, method: "GET", route: "/removed", elapsed_us: 200, queries: ["select"], start_t: 2000)

    # /tie has same app query count (2) even though latency jumped 500x -> latency stays advisory!
    # /added is new on after side with 5 queries -> marked added, NOT a regression.
    after = request_jsonl(span: 1, method: "GET", route: "/tie", elapsed_us: 50_000, queries: %w[select select], start_t: 10) +
            request_jsonl(span: 20, method: "GET", route: "/gain", elapsed_us: 400, queries: ["select"], start_t: 60_000) +
            request_jsonl(span: 40, method: "POST", route: "/added", elapsed_us: 300, queries: Array.new(5, "insert"), start_t: 70_000)

    with_captures(before, after) do |before_path, after_path|
      code, out, err = run_cli("diff", "--format", "json", "--fail-on-query-increase", before_path, after_path)
      assert_equal 0, code, err
      doc = JSON.parse(out)
      assert_equal "pass", doc["status"]
      assert_equal 0, doc["summary"]["regressed"]
      assert_equal 1, doc["summary"]["improved"]
      assert_equal 1, doc["summary"]["unchanged"]
      assert_equal 1, doc["summary"]["added"]
      assert_equal 1, doc["summary"]["missing"]

      tie = doc["routes"].find { |r| r["route"] == "/tie" }
      assert_equal "unchanged", tie["status"]
      assert_equal 0, tie["delta"]["max_queries"]
      assert_equal 49_900, tie["delta"]["p95_us"]

      added = doc["routes"].find { |r| r["route"] == "/added" }
      assert_equal "added", added["status"]
      assert_nil added["before"]
      assert_nil added["delta"]
      assert_equal 5, added["after"]["max_queries"]
    end
  end

  def test_diff_incomplete_and_dropped_captures_exit_3_unless_allowed
    clean = request_jsonl(span: 1, method: "GET", route: "/users", elapsed_us: 200, queries: ["select"])
    incomplete = clean +
                 '{"v":1,"kind":"request.start","run":"diff","pid":1,"lane":2,"span":9,"parent":0,"t":500,"method":"GET","route":"/cut"}' + "\n"

    with_captures(clean, incomplete) do |before_path, after_path|
      code, out, err = run_cli("diff", before_path, after_path)
      assert_equal 3, code, err
      assert_includes out, "status=truncated"
      assert_includes out, "incomplete=0/1"
      assert_includes out, "warning: incomplete comparison (before: incomplete=0 dropped=0; after: incomplete=1 dropped=0)"

      code_allow, out_allow, = run_cli("diff", "--allow-incomplete", before_path, after_path)
      assert_equal 0, code_allow
      assert_includes out_allow, "status=pass"
    end

    # Dropped events via --max-bytes also triggers exit 3
    code_drop, out_drop, = run_cli("diff", "--format", "json", "--max-bytes", "300", N_PLUS_ONE_FIXTURE, BATCHED_FIXTURE)
    assert_equal 3, code_drop
    doc = JSON.parse(out_drop)
    assert_equal "truncated", doc["status"]
    assert_operator doc["summary"]["dropped_before"], :>, 0
  end

  def test_no_shared_routes_warns_without_failing_the_query_gate
    before = request_jsonl(span: 1, method: "GET", route: "/users", elapsed_us: 100)
    after = request_jsonl(span: 1, method: "POST", route: "/users", elapsed_us: 100, queries: ["insert"])
    with_captures(before, after) do |left, right|
      code, out, err = run_cli("diff", "--fail-on-query-increase", left, right)
      assert_equal 0, code, err
      assert_includes out, "warning: no shared routes"
      assert_includes out, "added=1 missing=1"

      code, out, = run_cli("diff", "--format", "json", left, right)
      assert_equal 0, code
      doc = JSON.parse(out)
      assert_equal ["no_shared_routes"], doc["warnings"]
      assert_equal 0, doc["summary"]["compared"]
      assert_empty doc["regressions"]
    end
  end

  def test_diff_empty_reports_and_usage_errors
    hello_only = "{\"v\":1,\"kind\":\"hello\",\"run\":\"d\",\"pid\":1,\"lane\":0,\"span\":0,\"parent\":0,\"t\":1,\"name\":\"road\"}\n"
    with_captures(hello_only, hello_only) do |before_path, after_path|
      code, out, err = run_cli("diff", "--format", "json", before_path, after_path)
      assert_equal 0, code, err
      doc = JSON.parse(out)
      assert_equal "pass", doc["status"]
      assert_equal [], doc["routes"]
      assert_equal ["no_shared_routes"], doc["warnings"]
    end

    with_captures("", hello_only) do |before_path, after_path|
      code, out, = run_cli("diff", "--format", "json", before_path, after_path)
      assert_equal 2, code
      assert_equal "missing", JSON.parse(out)["status"]
      assert_empty JSON.parse(out)["warnings"]
    end

    code, _, err = run_cli("diff", BATCHED_FIXTURE)
    assert_equal 2, code
    assert_includes err, "expected BEFORE and AFTER"

    code, _, err = run_cli("diff", "-", "-")
    assert_equal 2, code
    assert_includes err, "cannot read both BEFORE and AFTER from stdin"

    code, _, err = run_cli("diff", "--format", "yaml", N_PLUS_ONE_FIXTURE, BATCHED_FIXTURE)
    assert_equal 2, code
    assert_includes err, "unsupported format"

    code, _, err = run_cli("diff", "/missing/before.jsonl", BATCHED_FIXTURE)
    assert_equal 2, code
    assert_includes err, "cannot read capture"
  end

  def test_require_route_catches_missing_after_before_both_and_deduplicates
    # GET /workshops improved (6 -> 2), but POST /workshops/bulk is missing from after (BATCHED_FIXTURE).
    code, out, err = run_cli(
      "diff", N_PLUS_ONE_FIXTURE, BATCHED_FIXTURE,
      "--require-route", "GET /workshops",
      "--require-route", "POST /workshops/bulk",
      "--require-route", "GET /workshops",
      "--require-route", "DELETE /never-seen"
    )
    assert_equal 1, code, err
    assert_includes out, "FAIL missing_route POST /workshops/bulk before=1 after=0 missing=after"
    assert_includes out, "FAIL missing_route DELETE /never-seen before=0 after=0 missing=both"
    refute_includes out, "FAIL missing_route GET /workshops"
    refute_includes out, "FAIL query_increase"
    assert_includes out, "required=3 missing_required=2"

    # Reversed: POST /workshops/bulk is missing in before; pretty JSON keeps coverage separate from regressions.
    code_rev, out_rev, err_rev = run_cli(
      "diff", "--format", "json", "--pretty", BATCHED_FIXTURE, N_PLUS_ONE_FIXTURE,
      "--require-route", "GET /workshops",
      "--require-route", "POST /workshops/bulk",
      "--require-route", "GET /workshops"
    )
    assert_equal 1, code_rev, err_rev
    assert_includes out_rev, "\n  \"coverage_failures\": ["
    doc = JSON.parse(out_rev)
    assert_equal "fail", doc["status"]
    assert_equal 1, doc["exit_code"]
    assert_equal ["GET /workshops", "POST /workshops/bulk"], doc["required_routes"]
    assert_equal [
      {
        "method" => "POST",
        "route" => "/workshops/bulk",
        "before_requests" => 0,
        "after_requests" => 1,
        "missing_in" => "before"
      }
    ], doc["coverage_failures"]

    # Without --fail-on-query-increase, text does not emit FAIL query_increase even when GET /workshops regressed.
    code_txt, out_txt, = run_cli(
      "diff", BATCHED_FIXTURE, N_PLUS_ONE_FIXTURE,
      "--require-route", "POST /workshops/bulk"
    )
    assert_equal 1, code_txt
    assert_includes out_txt, "FAIL missing_route POST /workshops/bulk before=0 after=1 missing=before"
    refute_includes out_txt, "FAIL query_increase"

    # Default diff without --require-route keeps 0.4.1 JSON keys unchanged.
    code_def, out_def, = run_cli("diff", "--format", "json", N_PLUS_ONE_FIXTURE, BATCHED_FIXTURE)
    assert_equal 0, code_def
    default_doc = JSON.parse(out_def)
    refute default_doc.key?("required_routes")
    refute default_doc.key?("coverage_failures")
  end

  def test_require_route_passes_when_covered_and_checks_exact_method_and_no_globs
    # Both captures have GET /workshops
    code, out, err = run_cli(
      "diff", "--format", "json", N_PLUS_ONE_FIXTURE, BATCHED_FIXTURE,
      "--require-route", "GET /workshops"
    )
    assert_equal 0, code, err
    doc = JSON.parse(out)
    assert_equal "pass", doc["status"]
    assert_equal [], doc["coverage_failures"]

    # Wrong method (GET instead of POST) and glob-like pattern do not match.
    code_bad, out_bad, = run_cli(
      "diff", "--format", "json", N_PLUS_ONE_FIXTURE, N_PLUS_ONE_FIXTURE,
      "--require-route", "GET /workshops/bulk",
      "--require-route", "GET /workshops*"
    )
    assert_equal 1, code_bad
    failures = JSON.parse(out_bad)["coverage_failures"]
    assert_equal ["GET /workshops/bulk", "GET /workshops*"], failures.map { |f| "#{f["method"]} #{f["route"]}" }
    assert_equal %w[both both], failures.map { |f| f["missing_in"] }
  end

  def test_require_route_combined_gates_exit_precedence_and_overflow_bucket
    # Combined --fail-on-query-increase + --require-route emits BOTH failure types in text and JSON.
    code, out, err = run_cli(
      "diff", "--fail-on-query-increase", "--require-route", "POST /workshops/bulk",
      BATCHED_FIXTURE, N_PLUS_ONE_FIXTURE
    )
    assert_equal 1, code, err
    assert_includes out, "FAIL query_increase GET /workshops before=2 after=6 (+4)"
    assert_includes out, "FAIL missing_route POST /workshops/bulk before=0 after=1 missing=before"

    # Disjoint captures and hello-only captures preserve no_shared_routes warning while failing coverage.
    hello_only = "{\"v\":1,\"kind\":\"hello\",\"run\":\"d\",\"pid\":1,\"lane\":0,\"span\":0,\"parent\":0,\"t\":1,\"name\":\"road\"}\n"
    code_hello, out_hello, = run_cli(
      "diff", "--format", "json", "-", "-", # sanity checked below; use files for both
      "--require-route", "GET /workshops"
    )
    assert_equal 2, code_hello
    assert_equal "", out_hello

    with_captures(hello_only, hello_only) do |left, right|
      code_h, out_h, = run_cli("diff", "--format", "json", left, right, "--require-route", "GET /workshops")
      assert_equal 1, code_h
      doc_h = JSON.parse(out_h)
      assert_equal ["no_shared_routes"], doc_h["warnings"]
      assert_equal "both", doc_h["coverage_failures"][0]["missing_in"]
    end

    # Empty capture takes exit 2 precedence over missing required routes.
    with_captures("", hello_only) do |left, right|
      code_empty, out_empty, = run_cli("diff", "--format", "json", left, right, "--require-route", "GET /workshops")
      assert_equal 2, code_empty
      assert_equal "missing", JSON.parse(out_empty)["status"]
    end

    # Incomplete request cannot satisfy required route; damaged input exits 3, --allow-incomplete exits 1.
    complete_req = request_jsonl(span: 1, method: "GET", route: "/workshops", elapsed_us: 100, queries: ["select"])
    incomplete_req = "{\"v\":1,\"kind\":\"request.start\",\"run\":\"d\",\"pid\":1,\"lane\":1,\"span\":1,\"parent\":0,\"t\":10,\"method\":\"GET\",\"route\":\"/workshops\"}\n"
    with_captures(complete_req, incomplete_req) do |left, right|
      code_trunc, out_trunc, = run_cli("diff", left, right, "--require-route", "GET /workshops")
      assert_equal 3, code_trunc
      assert_includes out_trunc, "status=truncated"

      code_allow, out_allow, = run_cli("diff", "--allow-incomplete", left, right, "--require-route", "GET /workshops")
      assert_equal 1, code_allow
      assert_includes out_allow, "FAIL missing_route GET /workshops before=1 after=0 missing=after"
    end

    # Catch-all overflow bucket "(other)" cannot satisfy a named route.
    overflow = request_jsonl(span: 1, method: "GET", route: "(other)", elapsed_us: 100, queries: ["select"])
    code_ovf, out_ovf, = run_cli("diff", "-", BATCHED_FIXTURE, "--require-route", "GET /workshops", stdin: overflow)
    assert_equal 1, code_ovf
    assert_includes out_ovf, "FAIL missing_route GET /workshops before=0 after=1 missing=before"

    # Stdin on AFTER side works with --require-route.
    code_stdin, out_stdin, = run_cli("diff", BATCHED_FIXTURE, "-", "--require-route", "GET /workshops", stdin: overflow)
    assert_equal 1, code_stdin
    assert_includes out_stdin, "FAIL missing_route GET /workshops before=1 after=0 missing=after"
  end

  def test_require_route_rejects_malformed_and_sensitive_values_without_echoing
    [
      "",
      "GET",
      "/workshops",
      "get /workshops",
      "NOPE /workshops",
      "GET /workshops /extra",
      "GET (other)",
      "GET /users?token=SECRET-CANARY",
      "GET /users/alice@example.com",
      "GET https://user:SECRET-CANARY@example.com/x",
      "GET /users\nPOST /other"
    ].each do |bad|
      code, _, err = run_cli("diff", "--require-route", bad, BATCHED_FIXTURE, N_PLUS_ONE_FIXTURE)
      assert_equal 2, code, "expected exit 2 for #{bad.inspect}"
      assert_includes err, "invalid --require-route"
      refute_includes err, "SECRET-CANARY"
      refute_includes err, "alice@example.com"
    end
  end
end
