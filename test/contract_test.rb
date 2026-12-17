if RUBY_ENGINE == "spinel"
  puts "CRuby minitest (run bundle exec rake test)"
  exit 77
else
require "minitest/autorun"
require "stringio"
require_relative "../examples/scenario"

class ContractTest < Minitest::Test
  FIXTURE = File.join(__dir__, "fixtures", "trace.txt")

  def capture
    out = StringIO.new
    old = $stdout
    $stdout = out
    yield
    out.string
  ensure
    $stdout = old
  end

  def trace = capture { run_scenarios }

  def test_matches_fixture
    File.write(FIXTURE, trace) if ENV["UPDATE_FIXTURE"]
    assert_equal File.read(FIXTURE), trace
  end

  def test_nothing_sensitive_is_recorded
    text = trace
    ["SECRET-CANARY", "alice@example.com", "boom:", "select *", "/Users/", "etc/passwd"].each do |bad|
      refute_includes text, bad
    end
  end

  def test_fibers_get_separate_lanes
    sink = new_sink
    f1 = Fiber.new do
      sink.request_start("GET", "/a")
      Fiber.yield
      sink.request_finish(200, "ok")
    end
    f2 = Fiber.new do
      sink.request_start("GET", "/b")
      sink.request_finish(200, "ok")
    end
    f1.resume
    f2.resume
    f1.resume
    assert_equal [1, 2, 2, 1], sink.events.map(&:lane)
    assert_equal 0, sink.orphans
  end

  def test_reset_after_fork_clears_state
    sink = new_sink
    sink.request_start("GET", "/a")
    sink.reset_after_fork("child", 42)
    sink.request_finish(200, "ok")
    assert_equal 1, sink.orphans
    assert_equal [], sink.events
    sink.request_start("GET", "/b")
    assert_includes sink.to_jsonl, "\"run\":\"child\",\"pid\":42"
  end

  def test_default_clock_is_integer_and_monotonic
    clock = SpinProfiler::Clock.new
    a = clock.now_us
    b = clock.now_us
    assert_kind_of Integer, a
    assert_operator b, :>=, a
  end

  def test_hosts_work_without_observer
    road = MiniRoad.new
    db = MiniDb.new
    assert_nil road.observer
    ran = false
    road.request("GET", "/x", 200) { db.query(1, "select", "miss", 1) { ran = true } }
    assert ran
  end
end
end
