# A forked worker gets its own pid and span ids on the sink the parent attached.
# Compile with:
#   "$SPINEL_ROOT/bin/spinel" --strict-require -I lib examples/fork_native.rb -o build/fork_native
require "spin_profiler"
require_relative "hosts"

def child_report(road, sink, path)
  road.request("GET", "/child", 200) { }
  first = sink.events[0]
  ok = sink.pid == Process.pid && sink.pid != 0 && sink.events.length == 2 &&
       first.kind == "request.start" && first.span == 1
  File.write(path, ok ? "ok" : "bad pid=#{sink.pid} events=#{sink.events.length}")
  exit!(0)
end

road = MiniRoad.new
sink = SpinProfiler::Collector.new(run: "fork", capacity: 64)
road.observer = sink
road.request("GET", "/parent", 200) { }
road.request("GET", "/parent", 200) { }
parent_pid = sink.pid

path = "build/fork_native.out"
File.delete(path) if File.exist?(path)
pid = fork { child_report(road, sink, path) }
Process.wait(pid)
result = File.exist?(path) ? File.read(path) : "child wrote nothing"
raise "child: #{result}" unless result == "ok"
raise "parent pid changed" unless sink.pid == parent_pid && parent_pid == Process.pid
raise "parent lost events" unless sink.events.length == 5
puts "fork_native: ok"
