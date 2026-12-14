# Explicit development boot and detach example.
# Production default stays off: do not load or attach unless explicitly enabled.
#
# Usage:
#   SPIN_PROFILER=1 ruby -Ilib examples/dev_boot.rb
#   ruby -Ilib examples/dev_boot.rb                  # disabled (default)

require_relative "hosts"

def boot_dev_profiler(road: nil, db: nil, report_io: $stderr, capture_path: nil)
  return nil unless ENV["SPIN_PROFILER"] == "1"
  require "spin_profiler"
  sink = SpinProfiler::Collector.new(
    run: "dev",
    report_io: report_io,
    capture_path: capture_path
  )
  SpinProfiler.attach(sink, road: road, db: db)
end

if $PROGRAM_NAME == __FILE__
  road = MiniRoad.new
  db = MiniDb.new

  # 1. Both Road and Spinoff attached only when SPIN_PROFILER=1.
  sink = boot_dev_profiler(road: road, db: db)

  road.request("GET", "/workshops/:id", 200) do
    road.phase("filters") { }
    road.phase("handler") do
      db.query(1, "select", "miss", 1, "app/routes.rb:12") { }
      db.query(2, "select", "hit", 4, "app/routes.rb:18") { }
    end
  end

  # 2. Explicit detach closes any in-flight open spans and capture file handle.
  SpinProfiler.detach(sink, road: road, db: db) if sink
end
