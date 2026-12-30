# Portable Spinel and CRuby smoke test for spin-profiler package consumers.
require "spin_profiler"
version_before = SpinProfiler::VERSION
require "spin-profiler"
raise "version changed after hyphenated require" unless SpinProfiler::VERSION == version_before

raise "unexpected Road constant" unless defined?(Road).nil?
raise "unexpected Spinoff constant" unless defined?(Spinoff).nil?
raise "unexpected host-only Report" unless defined?(SpinProfiler::Report).nil?
raise "unexpected host-only CLI" unless defined?(SpinProfiler::CLI).nil?
raise "unexpected host-only BuildProfile" unless defined?(SpinProfiler::BuildProfile).nil?
raise "unexpected opt-in TelemetryExport" unless defined?(SpinProfiler::TelemetryExport).nil?

class FixedClock < SpinProfiler::Clock
  def initialize = @t = 100

  def now_us
    @t += 10
    @t
  end
end

# 1. Synthetic span capture with redaction, source sanitization, and no framework host.
sink = SpinProfiler::Collector.new(clock: FixedClock.new, run: "index-test", pid: 0)
sink.mark_attached
sink.hello("custom", "request,query")

sink.request_start("GET", "/users/alice@example.com/sk_live_secret123?token=hunter2#frag")
sink.phase_start("handler")
SpinProfiler.with_source("app/orders.rb:19") do
  sink.query_start(1, "select", "hit", "")
  sink.query_finish(2, "ok")
end
sink.query_start(2, "select", "miss", "/etc/passwd:1")
sink.query_finish(1, "ok")
sink.query_start(3, "select", "miss", "../secret.rb:2")
sink.query_finish(1, "ok")
sink.phase_finish("ok")
sink.request_finish(200, "ok")

req = sink.last_request
raise "missing request report" if req.nil?
raise "bad redacted route: #{req.route}" unless req.route == "/users/:redacted/:redacted"

jsonl = sink.to_jsonl
report_json = sink.to_report_json
["hunter2", "alice@example.com", "sk_live_secret123", "/etc/passwd", "../secret.rb"].each do |secret|
  raise "leaked #{secret} in jsonl" if jsonl.include?(secret)
  raise "leaked #{secret} in report" if report_json.include?(secret)
end
raise "missing relative source" unless jsonl.include?("\"source\":\"app/orders.rb:19\"")

puts req.to_line(sink.dropped)

# 2. Assertions and diagnostics on portable collector.
ok_val = SpinProfiler.assert_queries(sink, max: 1) do
  SpinProfiler.assert_no_n_plus_one(sink, threshold: 3) do
    sink.request_start("GET", "/items/:id")
    sink.query_start(10, "select", "hit", "app/items.rb:8")
    sink.query_finish(1, "ok")
    sink.request_finish(200, "ok")
    "clean"
  end
end

n_plus_one_status = begin
  SpinProfiler.assert_no_n_plus_one(sink, threshold: 3) do
    sink.request_start("GET", "/items")
    3.times do
      sink.query_start(11, "select", "hit", "app/items.rb:15")
      sink.query_finish(1, "ok")
    end
    sink.request_finish(200, "ok")
  end
  "passed"
rescue SpinProfiler::AssertionError => e
  e.status
end

puts "assertions: ok=#{ok_val} n_plus_one=#{n_plus_one_status}"

growth_ok = SpinProfiler.assert_query_growth(sink, sizes: [1, 5]) do |n|
  sink.request_start("GET", "/items")
  sink.query_start(10, "select", "hit", "app/items.rb:8")
  sink.query_finish(n, "ok")
  sink.query_start(12, "select", "hit", "app/items.rb:12")
  sink.query_finish(n, "ok")
  sink.request_finish(200, "ok")
  "n#{n}"
end

growth_fail = begin
  SpinProfiler.assert_query_growth(sink, sizes: [1, 5]) do |n|
    sink.request_start("GET", "/items")
    sink.query_start(10, "select", "hit", "app/items.rb:8")
    sink.query_finish(n, "ok")
    n.times do
      sink.query_start(11, "select", "hit", "app/items.rb:15")
      sink.query_finish(1, "ok")
    end
    sink.request_finish(200, "ok")
  end
  "passed"
rescue SpinProfiler::AssertionError => e
  e.status
end

puts "growth: ok=#{growth_ok} fail=#{growth_fail}"

# 3. Bounded rings, route/statement caps, and bounded JSONL export.
bounded = SpinProfiler::Collector.new(
  clock: FixedClock.new,
  run: "bounded",
  pid: 0,
  capacity: 4,
  max_requests: 1,
  max_routes: 1,
  max_statements: 1,
  max_export_bytes: 220
)
bounded.request_start("GET", "/first")
bounded.query_start(1, "select", "hit", "")
bounded.query_finish(1, "ok")
bounded.request_finish(200, "ok")

bounded.request_start("GET", "/second")
bounded.query_start(2, "select", "hit", "")
bounded.query_finish(1, "ok")
bounded.request_finish(200, "ok")

bounded_jsonl = bounded.to_jsonl
raise "export exceeded cap: #{bounded_jsonl.bytesize}" if bounded_jsonl.bytesize > 220
raise "expected dropped events" unless bounded.dropped > 0
raise "expected dropped requests" unless bounded.dropped_requests == 1
raise "expected dropped routes" unless bounded.dropped_routes == 1
raise "expected dropped statements" unless bounded.dropped_statements == 1
raise "expected (other) route overflow" unless bounded.last_request.route == "(other)"

puts "bounded: events=#{bounded.events.length} dropped_events=#{bounded.dropped} " \
     "dropped_requests=#{bounded.dropped_requests} dropped_routes=#{bounded.dropped_routes} " \
     "dropped_statements=#{bounded.dropped_statements} route=#{bounded.last_request.route} " \
     "export_ok=#{bounded_jsonl.bytesize <= 220}"
