# Native Spinel verification using literal `require "spin_profiler"`.
# Compile with:
#   "$SPINEL_ROOT/bin/spinel" --strict-require -I lib examples/report_native.rb -o build/report_native
require "spin_profiler"
require_relative "hosts"

class NativeClock < SpinProfiler::Clock
  def initialize
    @t = 100
  end

  def now_us
    @t += 10
    @t
  end
end

road = MiniRoad.new
db = MiniDb.new
sink = SpinProfiler::Collector.new(
  clock: NativeClock.new,
  run: "native",
  pid: 0,
  capacity: 64,
  max_requests: 8,
  max_spans_per_request: 16,
  report_io: $stdout
)
SpinProfiler.attach(sink, road: road, db: db)

# Request with phases, queries, nested request, and standalone query.
road.request("GET", "/workshops/:id", 200) do
  road.phase("filters") { }
  road.phase("handler") do
    db.query(1, "select", "miss", 1, "app/routes.rb:12") { }
    road.request("GET", "/internal/badge", 200) do
      db.query(2, "select", "hit", 1, "app/badge.rb:4") { }
    end
  end
end

db.query(3, "select", "hit", 5, "app/jobs.rb:8") { }

SpinProfiler.detach(sink, road: road, db: db)
puts sink.to_report_json
