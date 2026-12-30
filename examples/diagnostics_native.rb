# Native Spinel verification of diagnostics, explicit source labels, and assertions.
# Compile with:
#   "$SPINEL_ROOT/bin/spinel" --strict-require -I lib examples/diagnostics_native.rb -o build/diagnostics_native
require "spin_profiler"
require_relative "hosts"

class StepClock < SpinProfiler::Clock
  def initialize = @t = 100

  def now_us
    @t += 1000
    @t
  end
end

road = MiniRoad.new
db = MiniDb.new
sink = SpinProfiler::Collector.new(clock: StepClock.new, run: "native-diag", pid: 0)
SpinProfiler.attach(sink, road:, db:)

# 1. N+1 loop with explicit source label
road.request("GET", "/workshops", 200) do
  db.query(1, "select", "hit", 4) {}
  SpinProfiler.with_source("app/workshops.rb:24") do
    4.times { db.query(2, "select", "hit", 1) {} }
  end
end

# 2. Batched equivalent with unavailable source
road.request("GET", "/workshops/batched", 200) do
  db.query(1, "select", "hit", 4) {}
  db.query(3, "select", "hit", 4) {}
end

res = sink.diagnostics(n_plus_one_threshold: 3, slow_query_us: 50_000)
puts res.to_text

# 3. Assertions pass on batched, fail on loop, and clean up on exception
batched_val = SpinProfiler.assert_queries(sink, max: 2) do
  SpinProfiler.assert_no_n_plus_one(sink, threshold: 3) do
    road.request("GET", "/workshops/batched", 200) do
      db.query(1, "select", "hit", 4) {}
      db.query(3, "select", "hit", 4) {}
    end
    "ok"
  end
end
puts "batched=#{batched_val}"

loop_status = begin
  SpinProfiler.assert_no_n_plus_one(sink, threshold: 3) do
    road.request("GET", "/workshops", 200) do
      3.times { db.query(2, "select", "hit", 1) {} }
    end
  end
  "passed"
rescue SpinProfiler::AssertionError => e
  e.status
end
puts "loop=#{loop_status}"

boom_caught = begin
  SpinProfiler.assert_queries(sink, max: 1) { raise "boom" }
  "none"
rescue RuntimeError => e
  e.message
end
puts "after_boom=#{boom_caught}"

# Scope was cleaned up after exception; next assertion passes cleanly.
puts "post_cleanup=#{SpinProfiler.assert_queries(sink, max: 1) do
  db.query(1, "select", "hit", 1) {}
  "clean"
end}"

# 4. Query growth assertion: batched 2/2/2 passes, N+1 2/5/11 fails, mixin works natively.
growth_val = SpinProfiler.assert_query_growth(sink, sizes: [1, 4, 10]) do |n|
  road.request("GET", "/workshops/batched", 200) do
    db.query(1, "select", "hit", n) {}
    db.query(3, "select", "hit", n) {}
  end
  "size-#{n}"
end

growth_fail = begin
  SpinProfiler.assert_query_growth(sink, sizes: [1, 4, 10]) do |n|
    road.request("GET", "/workshops", 200) do
      db.query(1, "select", "hit", n) {}
      n.times { db.query(2, "select", "hit", 1) {} }
    end
  end
  "passed"
rescue SpinProfiler::AssertionError => e
  "#{e.status}:#{e.result["counts"].join("/")}"
end

class NativeGrowthHarness
  include SpinProfiler::Assertions

  def initialize(sink) = @profiler_sink = sink
  attr_reader :profiler_sink
end

harness = NativeGrowthHarness.new(sink)
mixin_val = harness.assert_queries(max: 2) do
  harness.assert_no_n_plus_one(threshold: 3) do
    harness.assert_query_growth(sizes: [1, 5]) do |n|
      db.query(1, "select", "hit", n) {}
      "mixin-#{n}"
    end
  end
end

puts "growth=#{growth_val} fail=#{growth_fail} mixin=#{mixin_val}"
