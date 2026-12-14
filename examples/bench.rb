require_relative "../lib/spin_profiler"
require_relative "hosts"

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

def run(db, n)
  i = 0
  t = now
  while i < n
    db.query(1, "select", "hit", 1) { }
    i += 1
  end
  ((now - t) * 1_000_000_000 / n).to_i
end

n = 1_000_000
db = MiniDb.new
puts "absent(nil observer): #{run(db, n)} ns/query"
db.observer = SpinProfiler::Sink.new(SpinProfiler::Clock.new, "bench", 0, 1000)
puts "enabled(ring 1000):   #{run(db, n)} ns/query"
