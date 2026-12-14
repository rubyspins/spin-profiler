require_relative "../lib/spin_profiler"
require_relative "hosts"

# Fixed clock: every reading advances 10 microseconds.
class StepClock < SpinProfiler::Clock
  def initialize
    @t = 1000
  end

  def now_us
    @t += 10
    @t
  end
end

# Raises from a callback.
class BoomSink < SpinProfiler::Sink
  def query_start(statement, operation, cache, source)
    raise "boom: SELECT secret FROM users"
  end
end

# Queries the instrumented database from inside its own callback.
class ChattySink < SpinProfiler::Sink
  def initialize(clock, db)
    super(clock, "chatty", 0, 100)
    @db = db
  end

  def on_event(event)
    @db.query(99, "select", "miss", 1) { } if event.kind == "request.finish"
  end
end

def new_sink(run = "r1", capacity = 100)
  SpinProfiler::Sink.new(StepClock.new, run, 0, capacity)
end

def section(title, sink)
  puts "# #{title}"
  print sink.to_jsonl
  puts "# dropped=#{sink.dropped} orphans=#{sink.orphans} skipped=#{sink.skipped} errors=#{sink.internal_errors}"
end

def run_scenarios
  # 1. GET /workshops/:id on both hosts: phases, a repeated query, nested transactions, a failure.
  road = MiniRoad.new
  db = MiniDb.new
  sink = new_sink
  road.observer = sink
  db.observer = sink
  road.request("GET", "/workshops/:id", 200) do
    road.phase("filters") { }
    road.phase("handler") do
      db.query(1, "select", "miss", 1, "app/routes.rb:12") { }
      db.query(1, "select", "hit", 1, "app/routes.rb:12") { }
      db.transaction("app/routes.rb:20") do
        db.query(2, "update", "miss", 1) { }
        begin
          db.transaction do
            db.query(3, "insert", "miss", -1) { raise "constraint failed for 'alice@example.com'" }
          end
        rescue StandardError
        end
      end
    end
  end
  section("request", sink)

  # 2. Unmatched route and standalone SQL outside any request.
  sink = new_sink("r2")
  road.observer = sink
  db.observer = sink
  road.request("BREW", "(unmatched)", 404) { }
  db.transaction { db.query(4, "select", "unknown", -1, "/Users/me/app/x.rb:1") { } }
  db.query(5, "vacuum", "hit", 0) { }
  section("standalone", sink)

  # 3. Observer errors never reach the application.
  road = MiniRoad.new
  db = MiniDb.new
  boom = BoomSink.new(StepClock.new, "boom", 0, 100)
  road.observer = boom
  db.observer = boom
  road.request("GET", "/x", 200) { db.query(1, "select", "miss", 1) { } }
  section("callback error", boom)
  puts "# host_errors=#{road.observer_errors + db.observer_errors}"

  # 4. Replacing the observer mid-request: finish goes to the sink that saw the start.
  road = MiniRoad.new
  a = new_sink("a")
  b = new_sink("b")
  road.observer = a
  road.request("GET", "/swap", 200) { road.observer = b }
  road.request("GET", "/after", 200) { }
  section("replace a", a)
  section("replace b", b)

  # 5. Detach mid-request, then close what stays open.
  road = MiniRoad.new
  c = new_sink("c")
  road.observer = c
  road.request("GET", "/detach", 200) { road.observer = nil }
  d = new_sink("d")
  d.request_start("GET", "/abandoned")
  d.query_start(7, "select", "miss", "")
  d.query_finish(1, "ok") # matches the query
  d.phase_finish("ok")    # no phase open: orphan
  d.close_open
  section("detach a", c)
  section("incomplete", d)

  # 6. Bounded retention: oldest events drop, the count stays visible.
  e = new_sink("e", 4)
  3.times do
    e.request_start("GET", "/n")
    e.request_finish(200, "ok")
  end
  section("dropped", e)

  # 7. Recursive instrumentation: callbacks made from inside the sink are skipped.
  db = MiniDb.new
  road = MiniRoad.new
  f = ChattySink.new(StepClock.new, db)
  road.observer = f
  db.observer = f
  road.request("GET", "/chatty", 200) { }
  section("recursion", f)

  # 8. Allowlist: values outside it never reach the record.
  g = new_sink("g")
  g.request_start("GET", "/users/:id\"\n?token=SECRET-CANARY")
  g.query_start(1, "select * from users where pw='SECRET-CANARY'", "weird", "../../etc/passwd")
  g.query_finish(1, "SECRET-CANARY")
  g.request_finish(200, "ok")
  section("allowlist", g)
end
