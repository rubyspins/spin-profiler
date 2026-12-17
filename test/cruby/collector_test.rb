require "minitest/autorun"
require "json"
require "open3"
require "stringio"
require "tmpdir"
require "rbconfig"
require_relative "../../lib/spin_profiler"
require_relative "../../lib/spin_profiler/report"
require_relative "../../examples/hosts"

class CollectorTest < Minitest::Test
  class FixedClock < SpinProfiler::Clock
    def initialize(step = 10, start = 1000)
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
      v = @times[@idx] || @times.last
      @idx += 1
      v
    end
  end

  def test_index_ring_preserves_order_across_multiple_wraps
    ring = SpinProfiler::EventRing.new(3)
    events = (1..10).map { |i| SpinProfiler::Event.new("e#{i}", 1, i, 0, i * 10) }
    events.each { |e| ring.push(e) }

    assert_equal 3, ring.length
    assert_equal 7, ring.dropped
    assert_equal [8, 9, 10], ring.to_a.map(&:span)
  end

  def test_index_ring_zero_capacity_drops_safely
    ring = SpinProfiler::EventRing.new(0)
    3.times { |i| ring.push(SpinProfiler::Event.new("e", 1, i, 0, i)) }
    assert_equal 0, ring.length
    assert_equal 3, ring.dropped
    assert_equal [], ring.to_a
  end

  def test_sustained_load_bounded_retention_and_drops
    sink = SpinProfiler::Collector.new(
      clock: FixedClock.new(5),
      run: "sustained",
      pid: 1,
      capacity: 40,
      max_requests: 15
    )
    500.times do |i|
      sink.request_start("GET", "/items/:id")
      sink.query_start(1, "select", "hit", "app/items.rb:10")
      sink.query_finish(1, "ok")
      sink.request_finish(200, "ok")
    end

    assert_equal 40, sink.events.length
    assert_equal 500 * 4 - 40, sink.dropped
    assert_equal 15, sink.requests.length
    assert_equal 500 - 15, sink.dropped_requests
    assert_equal 0, sink.orphans
    assert_equal 0, sink.internal_errors
    # Chronological order preserved
    ts = sink.events.map(&:t)
    assert_equal ts.sort, ts
  end

  def test_caps_spans_per_request_and_marks_incomplete
    sink = SpinProfiler::Collector.new(
      clock: FixedClock.new(10),
      run: "cap",
      pid: 1,
      max_spans_per_request: 2
    )
    sink.request_start("GET", "/heavy")
    5.times do |i|
      sink.query_start(i + 1, "select", "miss", "")
      sink.query_finish(1, "ok")
    end
    sink.request_finish(200, "ok")

    req = sink.last_request
    assert req.incomplete?
    assert_equal 2, req.query_count
    assert_equal 3, req.dropped_spans
    assert_equal 3, sink.dropped_spans
    assert_equal 0, sink.orphans
    assert_includes req.to_line, "[incomplete]"
    assert_includes req.to_line, "spans=3"
  end

  def test_caps_route_and_statement_cardinality
    sink = SpinProfiler::Collector.new(
      clock: FixedClock.new(10),
      run: "card",
      pid: 1,
      max_routes: 2,
      max_statements: 2
    )
    ["/a", "/b", "/c", "/d"].each_with_index do |route, idx|
      sink.request_start("GET", route)
      sink.query_start(idx + 1, "select", "miss", "")
      sink.query_finish(1, "ok")
      sink.request_finish(200, "ok")
    end

    assert_equal ["/a", "/b", "(other)", "(other)"], sink.requests.map(&:route)
    assert_equal 2, sink.dropped_routes
    assert_equal [1, 2, -1, -1], sink.requests.map(&:slowest_query_id)
    assert_equal 2, sink.dropped_statements
  end

  def test_bounded_jsonl_export_size
    sink = SpinProfiler::Collector.new(
      clock: FixedClock.new(10),
      run: "exp",
      pid: 1,
      max_export_bytes: 300
    )
    10.times do
      sink.request_start("GET", "/x")
      sink.request_finish(200, "ok")
    end

    jsonl = sink.to_jsonl
    assert_operator jsonl.bytesize, :<=, 300
    assert_operator sink.export_dropped, :>, 0
    jsonl.each_line { |line| JSON.parse(line) }
  end

  def test_road_alone_spinoff_alone_both_and_direct
    # Road alone (no phases observed -> no invented phases)
    road_only = MiniRoad.new
    s1 = SpinProfiler::Collector.new(clock: FixedClock.new(10), run: "road", pid: 0)
    SpinProfiler.attach(s1, road: road_only)
    road_only.request("GET", "/ping", 200) { }
    assert_equal 1, s1.requests.length
    assert_equal [], s1.last_request.phases
    assert_equal 0, s1.last_request.query_count
    refute_includes s1.last_request.to_line, "phases:"

    # Spinoff alone (standalone traces)
    db_only = MiniDb.new
    s2 = SpinProfiler::Collector.new(clock: FixedClock.new(10), run: "db", pid: 0)
    SpinProfiler.attach(s2, db: db_only)
    db_only.transaction("app/job.rb:4") { db_only.query(7, "insert", "miss", 1) { } }
    db_only.query(8, "select", "hit", 2) { }
    assert_equal 0, s2.requests.length
    assert_equal 2, s2.standalone.length
    assert_equal "transaction", s2.standalone[0].kind
    assert_equal 7, s2.standalone[0].slowest_query_id
    assert_equal "query", s2.standalone[1].kind
    assert_equal 8, s2.standalone[1].slowest_query_id

    # Both attached + detach
    road = MiniRoad.new
    db = MiniDb.new
    out = StringIO.new
    s3 = SpinProfiler::Collector.new(clock: FixedClock.new(10), run: "both", pid: 0, report_io: out)
    SpinProfiler.attach(s3, road: road, db: db)
    road.request("POST", "/bookings", 201) do
      road.phase("handler") { db.query(11, "insert", "miss", 1) { } }
    end
    assert_includes out.string, "POST /bookings 201"
    assert_includes out.string, "slowest=#11"

    # Detach closes open spans and stops future recording
    s3.request_start("GET", "/inflight")
    SpinProfiler.detach(s3, road: road, db: db)
    assert_nil road.observer
    assert_nil db.observer
    assert_equal 2, s3.requests.length
    assert s3.last_request.incomplete?
    road.request("GET", "/after-detach", 200) { }
    assert_equal 2, s3.requests.length
  end

  def test_nested_request_stacks_and_interval_union
    # Scripted timestamps:
    # origin=0
    # outer req start=10, phase handler start=20, q1 [30, 50] (20us),
    # inner req start=60, q2 [70, 100] (30us), inner req finish=110 (50us),
    # handler finish=140 (120us -> excl = 120 - 20 - 50 = 50us),
    # outer req finish=160 (150us)
    clock = ScriptedClock.new([0, 10, 20, 30, 50, 60, 70, 100, 110, 140, 160])
    sink = SpinProfiler::Collector.new(clock: clock, run: "nest", pid: 0)
    sink.request_start("GET", "/outer")
    sink.phase_start("handler")
    sink.query_start(1, "select", "hit", "")
    sink.query_finish(1, "ok")
    sink.request_start("GET", "/inner")
    sink.query_start(2, "select", "miss", "")
    sink.query_finish(1, "ok")
    sink.request_finish(200, "ok")
    sink.phase_finish("ok")
    sink.request_finish(200, "ok")

    assert_equal 0, sink.orphans
    assert_equal 2, sink.requests.length

    inner, outer = sink.requests
    assert_equal "/inner", inner.route
    assert_equal 2, inner.parent # child of handler phase span 2
    assert_equal 50, inner.elapsed_us
    assert_equal 1, inner.query_count
    assert_equal 2, inner.slowest_query_id

    assert_equal "/outer", outer.route
    assert_equal 0, outer.parent
    assert_equal 150, outer.elapsed_us
    assert_equal 1, outer.query_count
    assert_equal 1, outer.slowest_query_id
    assert_equal 1, outer.phases.length
    assert_equal 120, outer.phases[0].inclusive_us
    assert_equal 50, outer.phases[0].exclusive_us
  end

  def test_interval_union_handles_overlaps_and_clamping
    ivs = [
      SpinProfiler::Interval.new(10, 40),
      SpinProfiler::Interval.new(20, 50),
      SpinProfiler::Interval.new(60, 70),
      SpinProfiler::Interval.new(65, 68)
    ]
    assert_equal 50, SpinProfiler::IntervalUnion.length(ivs, 0, 100)
    assert_equal 40, SpinProfiler::IntervalUnion.length(ivs, 15, 65)
    assert_equal 0, SpinProfiler::IntervalUnion.length([], 0, 100)
  end

  def test_opt_in_capture_permissions_and_bounded_rotation
    Dir.mktmpdir do |dir|
      path = File.join(dir, "capture.jsonl")
      sink = SpinProfiler::Collector.new(
        clock: FixedClock.new(10),
        run: "rot",
        pid: 1,
        capture_path: path,
        max_file_bytes: 250,
        max_files: 3
      )
      20.times do
        sink.request_start("GET", "/workshops/:id")
        sink.request_finish(200, "ok")
      end
      sink.close

      assert File.exist?(path)
      assert_equal 0o600, File.stat(path).mode & 0o777
      assert_operator sink.capture_writer.rotations, :>, 0
      files = Dir.glob(File.join(dir, "capture.jsonl*"))
      assert_operator files.length, :<=, 3
      files.each do |f|
        assert_equal 0o600, File.stat(f).mode & 0o777
        assert_operator File.size(f), :<=, 250
      end
    end
  end

  def test_unwritable_capture_and_report_io_do_not_raise
    bad_io = StringIO.new
    bad_io.close

    Dir.mktmpdir do |dir|
      # File where parent path is a regular file -> unwritable
      blocker = File.join(dir, "not_a_dir")
      File.write(blocker, "x")
      bad_path = File.join(blocker, "capture.jsonl")

      sink = SpinProfiler::Collector.new(
        clock: FixedClock.new(10),
        run: "safe",
        pid: 1,
        report_io: bad_io,
        capture_path: bad_path
      )

      road = MiniRoad.new
      SpinProfiler.attach(sink, road: road)
      ran = false
      road.request("GET", "/ok", 200) { ran = true }

      assert ran
      assert_equal 0, road.observer_errors
      assert sink.capture_writer.disabled?
      assert_operator sink.write_errors, :>=, 2
      assert_equal 1, sink.requests.length
    end
  end

  def test_synthetic_secret_redaction_across_all_outputs
    canaries = [
      "SECRET-CANARY-1",
      "alice@example.com",
      "sk_live_999999999999",
      "eyJhbGciOiJIUzI1NiJ9.payload",
      "supersecretpassword",
      "/Users/private/secret.rb"
    ]

    Dir.mktmpdir do |dir|
      cap = File.join(dir, "cap.jsonl")
      out = StringIO.new
      sink = SpinProfiler::Collector.new(
        clock: FixedClock.new(10),
        run: "dev token=SECRET-CANARY-1",
        pid: 1,
        report_io: out,
        capture_path: cap
      )
      sink.hello("road", "request,phase?k=SECRET-CANARY-1")
      sink.request_start("GET", "/users/alice@example.com/sk_live_999999999999?pw=supersecretpassword")
      sink.phase_start("handler SELECT * FROM users WHERE pw='SECRET-CANARY-1'")
      sink.query_start(1, "SELECT SECRET-CANARY-1", "SECRET-CANARY-1", "/Users/private/secret.rb:9")
      sink.query_finish(1, "SECRET-CANARY-1")
      sink.phase_finish("ok")
      sink.request_finish(200, "ok")

      sink.request_start("GET", "https://user:supersecretpassword@host/eyJhbGciOiJIUzI1NiJ9.payload")
      sink.query_start(2, "select", "hit", "app/routes.rb:1?tok=SECRET-CANARY-1")
      sink.query_finish(1, "ok")
      sink.request_finish(200, "ok")
      sink.close

      # Verify JSONL, live report IO, live report JSON, saved file, and offline Report
      report = SpinProfiler::Report.from_file(cap)
      outputs = [
        sink.to_jsonl,
        sink.to_report_json,
        out.string,
        File.read(cap),
        report.to_text,
        report.to_json
      ]
      outputs.each do |blob|
        canaries.each do |secret|
          refute_includes blob, secret, "Leaked #{secret} in output"
        end
      end

      assert_equal "/users/:redacted/:redacted", sink.requests[0].route
      assert_equal "(redacted)", sink.requests[1].route
      assert_equal "other", sink.requests[0].phases[0].name
    end
  end

  def test_concurrent_threads_have_no_cross_talk
    sink = SpinProfiler::Collector.new(
      run: "threads",
      pid: 1,
      capacity: 10_000,
      max_requests: 1_000
    )
    threads = 8.times.map do |tid|
      Thread.new do
        route = "/worker-#{tid}"
        stmt_id = tid + 1
        30.times do
          sink.request_start("GET", route)
          sink.phase_start("handler")
          sink.query_start(stmt_id, "select", "hit", "app/w.rb:#{tid + 1}")
          Thread.pass
          sink.query_finish(1, "ok")
          sink.phase_finish("ok")
          sink.request_finish(200, "ok")
        end
      end
    end
    threads.each(&:join)

    assert_equal 0, sink.orphans
    assert_equal 0, sink.skipped
    assert_equal 0, sink.internal_errors
    assert_equal 240, sink.requests.length
    sink.requests.each do |req|
      tid = req.route.delete_prefix("/worker-").to_i
      assert_equal 1, req.query_count
      assert_equal tid + 1, req.slowest_query_id
      assert_equal ["handler"], req.phases.map(&:name)
    end
  end

  def test_fork_isolation_auto_and_explicit
    skip "Process.fork not supported" unless Process.respond_to?(:fork)

    sink = SpinProfiler::Collector.new(clock: FixedClock.new(10), run: "parent", pid: Process.pid)
    sink.request_start("GET", "/parent-done")
    sink.request_finish(200, "ok")
    sink.request_start("GET", "/parent-open")

    # 1. Automatic PID change detection (without calling reset_after_fork)
    r1, w1 = IO.pipe
    pid1 = Process.fork do
      r1.close
      sink.request_start("GET", "/child-auto")
      sink.request_finish(201, "ok")
      w1.write(JSON.generate({
        pid: sink.pid,
        routes: sink.requests.map(&:route),
        events: sink.events.length,
        orphans: sink.orphans
      }))
      w1.close
      exit!(0)
    end
    w1.close
    data1 = JSON.parse(r1.read)
    r1.close
    Process.wait(pid1)

    assert_equal pid1, data1["pid"]
    assert_equal ["/child-auto"], data1["routes"]
    assert_equal 2, data1["events"]
    assert_equal 0, data1["orphans"]

    # 2. Explicit reset_after_fork
    r2, w2 = IO.pipe
    pid2 = Process.fork do
      r2.close
      sink.reset_after_fork("worker-2", Process.pid)
      sink.request_start("GET", "/child-explicit")
      sink.request_finish(204, "ok")
      w2.write(JSON.generate({
        run: sink.run,
        pid: sink.pid,
        routes: sink.requests.map(&:route)
      }))
      w2.close
      exit!(0)
    end
    w2.close
    data2 = JSON.parse(r2.read)
    r2.close
    Process.wait(pid2)

    assert_equal "worker-2", data2["run"]
    assert_equal pid2, data2["pid"]
    assert_equal ["/child-explicit"], data2["routes"]

    # Parent still has its own open request and completed request untouched
    sink.request_finish(200, "ok")
    assert_equal ["/parent-done", "/parent-open"], sink.requests.map(&:route)
  end

  def test_require_orders_initialize_once_without_warnings
    lib = File.expand_path("../../lib", __dir__)
    [
      'require "spin_profiler"; r2 = require "spin-profiler"; puts "#{SpinProfiler::VERSION}|#{r2}"',
      'require "spin-profiler"; r2 = require "spin_profiler"; puts "#{SpinProfiler::VERSION}|#{r2}"'
    ].each do |code|
      out, err, status = Open3.capture3(RbConfig.ruby, "-w", "-I#{lib}", "-e", code)
      assert status.success?, "stderr: #{err}"
      assert_equal "", err
      assert_includes out, "#{SpinProfiler::VERSION}|"
    end
  end

  def test_spin_manifest_and_root_loaders
    root = File.expand_path("../..", __dir__)
    manifest = File.read(File.join(root, "spin.toml"))
    package_section = manifest[/^\[package\]\s*\n(.*?)(?=^\[|\z)/m, 1]
    refute_nil package_section, "spin.toml must declare [package]"
    assert_equal "spin-profiler", package_section[/^\s*name\s*=\s*"([^"]+)"/, 1]
    if (manifest_version = package_section[/^\s*version\s*=\s*"([^"]+)"/, 1])
      assert_equal SpinProfiler::VERSION, manifest_version
    end

    [
      'require "spin_profiler"; require "spin-profiler"',
      'require "spin-profiler"; require "spin_profiler"'
    ].each do |imports|
      code = <<~RUBY
        #{imports}
        raise "host Report loaded" if defined?(SpinProfiler::Report)
        raise "host CLI loaded" if defined?(SpinProfiler::CLI)
        raise "host BuildProfile loaded" if defined?(SpinProfiler::BuildProfile)
        raise "opt-in TelemetryExport loaded" if defined?(SpinProfiler::TelemetryExport)
        puts SpinProfiler::VERSION
      RUBY
      out, err, status = Open3.capture3(RbConfig.ruby, "-w", "-I#{root}", "-e", code)
      assert status.success?, "stderr: #{err}"
      assert_equal "", err
      assert_equal "#{SpinProfiler::VERSION}\n", out
    end
  end

  def test_live_report_json_matches_offline_report_schema
    sink = SpinProfiler::Collector.new(clock: FixedClock.new(10), run: "parity", pid: 7)
    sink.request_start("GET", "/workshops/:id")
    sink.phase_start("filters")
    sink.phase_finish("ok")
    sink.phase_start("handler")
    sink.query_start(1, "select", "miss", "app/routes.rb:12")
    sink.query_finish(2, "ok")
    sink.phase_finish("ok")
    sink.request_finish(200, "ok")

    live = JSON.parse(sink.to_report_json)
    offline = JSON.parse(SpinProfiler::Report.from_jsonl(sink.to_jsonl).to_json)

    assert_equal 1, live["report_version"]
    assert_equal 1, live["event_schema"]
    assert_equal live["requests"], offline["requests"]
    assert_equal live["standalone"], offline["standalone"]
    assert_equal live["summary"]["request_count"], offline["summary"]["request_count"]
    assert_equal live["summary"]["dropped"], offline["summary"]["dropped"]
  end

  def test_dev_boot_example_is_off_by_default
    script = File.expand_path("../../examples/dev_boot.rb", __dir__)
    lib = File.expand_path("../../lib", __dir__)
    out, err, status = Open3.capture3({ "SPIN_PROFILER" => nil }, RbConfig.ruby, "-I#{lib}", script)
    assert status.success?, "stderr: #{err}"
    assert_equal "", out
    assert_equal "", err

    out2, err2, status2 = Open3.capture3({ "SPIN_PROFILER" => "1" }, RbConfig.ruby, "-I#{lib}", script)
    assert status2.success?, "stderr: #{err2}"
    assert_equal "", out2
    assert_includes err2, "[spin-profiler] GET /workshops/:id 200"
  end

  def test_matches_road_and_spinoff_hook_sequences
    sink = SpinProfiler::Collector.new(clock: FixedClock.new(10), run: "hooks", pid: 1)
    sink.hello("road", "request,phase")
    sink.hello("spinoff", "query,transaction,rows,phase")

    sink.request_start("GET", "/posts/:id(int)")
    sink.phase_start("around")
    sink.phase_start("before")
    sink.phase_finish("ok")
    sink.phase_start("handler")
    sink.phase_start("session.load")
    sink.phase_finish("ok")
    sink.query_start(1, "select", "miss", "")
    sink.phase_start("row")
    sink.query_start(1, "select", "temporary", "")
    sink.query_finish(2, "ok")
    sink.phase_finish("ok")
    sink.query_finish(1, "ok")
    sink.phase_start("render")
    sink.phase_finish("ok")
    sink.phase_finish("ok")
    sink.phase_start("after")
    sink.phase_finish("ok")
    sink.phase_finish("ok")
    sink.phase_start("session.save")
    sink.phase_finish("ok")
    sink.request_finish(200, "ok")

    assert_equal 0, sink.orphans
    assert_equal 0, sink.internal_errors
    req = sink.last_request
    assert_equal "/posts/:id(int)", req.route
    assert_equal 2, req.query_count
    assert_equal 1, req.slowest_query_id
    assert_includes req.phases.map(&:name), "session.load"
    assert_includes req.phases.map(&:name), "session.save"
    assert_includes req.phases.map(&:name), "row"
    assert_operator req.query_duration_us, :<, req.query_inclusive_us
  end
end
