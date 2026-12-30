require "minitest/autorun"
require "json"
require "open3"
require "shellwords"
require "stringio"
require "tmpdir"
require "rbconfig"
require_relative "../../lib/spin_profiler/cli"

class CLITest < Minitest::Test
  DESK_FIXTURE = File.expand_path("../fixtures/desk_trace.jsonl", __dir__)
  EXE = File.expand_path("../../exe/spin-profiler", __dir__)
  LIB = File.expand_path("../../lib", __dir__)

  def run_cli(*args, stdin: "")
    out = StringIO.new
    err = StringIO.new
    code = SpinProfiler::CLI.run(args, stdout: out, stderr: err, stdin: StringIO.new(stdin))
    [code, out.string, err.string]
  end

  def test_damaged_captures_cannot_silently_pass_ci
    path = File.expand_path("../fixtures/batched_trace.jsonl", __dir__)
    {
      "corrupt_lines" => "{broken",
      "unsupported_lines" => '{"v":2,"kind":"query.start"}',
      "orphans" => '{"v":1,"kind":"query.finish"}'
    }.each do |field, record|
      input = File.read(path) + "\n#{record}\n"
      code, out, = run_cli("check", "--format", "json", "-", stdin: input)
      assert_equal 3, code
      assert_equal 1, JSON.parse(out)["summary"][field]
      assert_equal 0, run_cli("check", "--allow-incomplete", "-", stdin: input).first
      assert_includes run_cli("summary", "-", stdin: input)[1], "invalid=1"
      code, out, = run_cli("diff", path, "-", stdin: input)
      assert_equal 3, code
      assert_includes out, "invalid records before=0 after=1"
      assert_equal 3, run_cli("diff", "-", path, stdin: input).first
      assert_equal 0, run_cli("diff", "--allow-incomplete", "-", path, stdin: input).first
    end
  end

  def test_unknown_events_alone_do_not_make_a_valid_capture
    input = '{"v":1,"kind":"unknown"}'
    assert_equal 2, run_cli("check", "-", stdin: input).first
    assert_equal 2, run_cli("diff", "-", DESK_FIXTURE, stdin: input).first
  end

  def test_version_and_help
    code, out, err = run_cli("version")
    assert_equal 0, code
    assert_equal "spin-profiler #{SpinProfiler::VERSION}\n", out
    assert_equal "", err

    code, out, = run_cli("--help")
    assert_equal 0, code
    assert_includes out, "Usage: spin-profiler"
  end

  def test_report_text_on_desk_fixture
    code, out, err = run_cli("report", DESK_FIXTURE)
    assert_equal 0, code, err
    assert_includes out, "GET /workshops 200 610us"
    assert_includes out, "phases: filters=25us(excl 25us), handler=370us(excl 120us), render=160us(excl 160us)"
    assert_includes out, "POST /workshops/:id/bookings 201 780us"
    assert_includes out, "slowest=#3 450us"
    assert_includes out, "GET (unmatched) 404 40us"
    assert_includes out, "STANDALONE query #4 (ok) 120us"
    assert_includes out, "summary: requests=3 standalone=1 incomplete=0"
  end

  def test_report_json_schema_on_desk_fixture
    code, out, err = run_cli("report", "--format", "json", DESK_FIXTURE)
    assert_equal 0, code, err
    doc = JSON.parse(out)

    assert_equal 1, doc["report_version"]
    assert_equal 1, doc["event_schema"]
    assert_equal 3, doc["summary"]["request_count"]
    assert_equal 1, doc["summary"]["standalone_count"]
    assert_equal 0, doc["summary"]["incomplete_count"]
    assert_equal 0, doc["summary"]["dropped"]["events"]

    list_req = doc["requests"][0]
    assert_equal "/workshops", list_req["route"]
    assert_equal 200, list_req["status"]
    assert_equal 610, list_req["elapsed_us"]
    assert_equal %w[filters handler render], list_req["phases"].map { |p| p["name"] }
    assert_equal 120, list_req["phases"][1]["exclusive_us"]
    assert_equal 1, list_req["queries"]["count"]
    assert_equal 250, list_req["queries"]["duration_us"]
    assert_equal 1, list_req["queries"]["slowest_id"]

    booking_req = doc["requests"][1]
    assert_equal "/workshops/:id/bookings", booking_req["route"]
    assert_equal 201, booking_req["status"]
    assert_equal 2, booking_req["queries"]["count"]
    assert_equal 530, booking_req["queries"]["duration_us"]
    assert_equal 3, booking_req["queries"]["slowest_id"]
    assert_equal 450, booking_req["queries"]["slowest_us"]
    assert_equal 1, booking_req["transactions"]["count"]

    unmatched = doc["requests"][2]
    assert_equal "(unmatched)", unmatched["route"]
    assert_equal [], unmatched["phases"]
  end

  def test_report_from_stdin_handles_overlapping_queries_incomplete_orphans_and_corrupt
    jsonl = <<~JSONL
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":10,"method":"GET","route":"/overlap"}
      {"v":1,"kind":"query.start","run":"r","pid":1,"lane":1,"span":2,"parent":1,"t":20,"operation":"select","statement":1,"cache":"hit"}
      {"v":1,"kind":"query.start","run":"r","pid":1,"lane":1,"span":3,"parent":1,"t":30,"operation":"select","statement":2,"cache":"miss"}
      {"v":1,"kind":"query.finish","run":"r","pid":1,"lane":1,"span":2,"parent":1,"t":50,"dur":30,"operation":"select","statement":1,"rows":1,"cache":"hit","outcome":"ok"}
      {"v":1,"kind":"query.finish","run":"r","pid":1,"lane":1,"span":3,"parent":1,"t":60,"dur":30,"operation":"select","statement":2,"rows":1,"cache":"miss","outcome":"ok"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":80,"dur":70,"method":"GET","route":"/overlap","status":200,"outcome":"ok"}
      {not valid json
      {"v":99,"kind":"request.start","run":"r","pid":1,"lane":1,"span":9,"parent":0,"t":90}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":99,"parent":0,"t":100,"dur":45,"method":"GET","route":"/rotated","status":200,"outcome":"ok"}
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":2,"span":1,"parent":0,"t":110,"method":"POST","route":"/crashed"}
    JSONL

    code, out, err = run_cli("report", "--format", "json", "-", stdin: jsonl)
    assert_equal 0, code, err
    doc = JSON.parse(out)

    assert_equal 1, doc["summary"]["corrupt_lines"]
    assert_equal 1, doc["summary"]["unsupported_lines"]
    assert_equal 1, doc["summary"]["orphans"]
    assert_equal 3, doc["summary"]["request_count"]
    assert_equal 2, doc["summary"]["incomplete_count"]

    overlap = doc["requests"][0]
    assert_equal 2, overlap["queries"]["count"]
    # Union of [20, 50] and [30, 60] is [20, 60] = 40us; inclusive sum is 60us
    assert_equal 40, overlap["queries"]["duration_us"]
    assert_equal 60, overlap["queries"]["inclusive_us"]

    rotated = doc["requests"][1]
    assert_equal "/rotated", rotated["route"]
    assert_equal true, rotated["incomplete"]
    assert_equal 45, rotated["elapsed_us"]

    crashed = doc["requests"][2]
    assert_equal "/crashed", crashed["route"]
    assert_equal true, crashed["incomplete"]
    assert_equal "incomplete", crashed["outcome"]
  end

  def test_report_redacts_tainted_capture_input
    tainted = <<~JSONL
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":10,"method":"GET","route":"/users/alice@example.com?token=SECRET-CANARY"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":20,"dur":10,"method":"GET","route":"/users/alice@example.com?token=SECRET-CANARY","status":200,"outcome":"ok"}
    JSONL
    code, out, err = run_cli("report", "--format", "json", stdin: tainted)
    assert_equal 0, code, err
    refute_includes out, "SECRET-CANARY"
    refute_includes out, "alice@example.com"
    doc = JSON.parse(out)
    assert_equal "/users/:redacted", doc["requests"][0]["route"]
  end

  def test_cli_error_exit_codes
    code, _, err = run_cli("bogus")
    assert_equal 2, code
    assert_includes err, "unknown command"

    code, _, err = run_cli("report", "--format", "xml", DESK_FIXTURE)
    assert_equal 2, code
    assert_includes err, "unsupported format"

    code, _, err = run_cli("report", "/nonexistent/path/capture.jsonl")
    assert_equal 2, code
    assert_includes err, "cannot read capture"
  end

  def test_report_max_bytes_tracks_dropped_events
    code, out, err = run_cli("report", "--format", "json", "--max-bytes", "500", DESK_FIXTURE)
    assert_equal 0, code, err
    doc = JSON.parse(out)
    assert_operator doc["summary"]["dropped"]["events"], :>, 0
  end

  def test_executable_runs_in_subprocess
    out, err, status = Open3.capture3(RbConfig.ruby, "-I#{LIB}", EXE, "report", "--format", "json", DESK_FIXTURE)
    assert status.success?, err
    doc = JSON.parse(out)
    assert_equal 1, doc["report_version"]
    assert_equal 3, doc["summary"]["request_count"]
  end

  def test_quickstart_example_runs_end_to_end
    script = File.expand_path("../../examples/quickstart.rb", __dir__)
    Dir.mktmpdir("spin-profiler-quickstart-") do |tmp|
      dir = File.join(tmp, "path with spaces")
      out, err, status = Open3.capture3(RbConfig.ruby, "-I#{LIB}", script, dir)
      assert status.success?, err
      assert_includes out, "FAIL query_budget GET /users actual=6 max=5"
      assert_includes out, "FAIL possible_n_plus_one GET /users"
      assert_includes out, "status=pass requests=2 failures=0"
      assert_includes out, "improved   GET     /users"
      assert_includes out, "6 -> 2 (-4)"
      assert_includes out, "+5  select  app/users.rb:12  0 -> 5"
      assert_includes out, "-1  select  app/users.rb:14  1 -> 0"
      assert_includes out, "FAIL missing_route POST /users before=0 after=0 missing=both"
      assert_includes out, "loop: spin-profiler assert_query_growth failed"
      assert_includes out, "batched: PASS (sizes=[1, 10, 100] stayed flat at 2 queries)"
      command = out.lines.find { |line| line.start_with?("$ spin-profiler check") }
      assert_equal "GET /users=5", Shellwords.split(command).last

      original = File.join(dir, "after.jsonl")
      File.write(original, "keep this capture")
      rerun, err, status = Open3.capture3(RbConfig.ruby, "-I#{LIB}", script, dir)
      assert status.success?, err
      assert_equal "keep this capture", File.read(original)
      assert_includes rerun, "6 -> 2 (-4)"
      assert_includes rerun, "+5  select  app/users.rb:12  0 -> 5"
    end
  end
end
