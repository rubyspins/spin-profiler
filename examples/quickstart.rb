# Self-contained quickstart: capture an N+1 query on GET /users, fail check,
# batch the query, and compare before/after captures with diff.
#
# Run:
#   ruby -Ilib examples/quickstart.rb

require "fileutils"
require "shellwords"
require "tmpdir"
require "spin_profiler"
require "spin_profiler/cli"

# Deterministic clock so the quickstart output is easy to reproduce.
class DemoClock < SpinProfiler::Clock
  def initialize = @time_us = 0
  def advance(delta_us) = @time_us += delta_us
  def now_us = @time_us
end

def record_health(sink, clock)
  sink.request_start("GET", "/health")
  clock.advance(80)
  sink.request_finish(200, "ok")
end

def record_users_n_plus_one(sink, clock)
  sink.request_start("GET", "/users")
  sink.query_start(1, "select", "hit", "app/users.rb:8")
  clock.advance(400)
  sink.query_finish(5, "ok")

  5.times do
    sink.query_start(2, "select", "hit", "app/users.rb:12")
    clock.advance(2_000)
    sink.query_finish(1, "ok")
  end

  clock.advance(200)
  sink.request_finish(200, "ok")
end

def record_users_batched(sink, clock)
  sink.request_start("GET", "/users")
  sink.query_start(1, "select", "hit", "app/users.rb:8")
  clock.advance(400)
  sink.query_finish(5, "ok")

  sink.query_start(3, "select", "hit", "app/users.rb:14")
  clock.advance(900)
  sink.query_finish(5, "ok")

  clock.advance(200)
  sink.request_finish(200, "ok")
end

def capture_to(path)
  clock = DemoClock.new
  sink = SpinProfiler::Collector.new(clock:, run: "quickstart", pid: 1, capture_path: path)
  sink.hello("road", "request,phase")
  sink.hello("spinoff", "query,transaction,rows")
  yield sink, clock
  sink.close
end

def run_step(title, argv)
  puts "== #{title}"
  puts "$ spin-profiler #{Shellwords.join(argv)}"
  code = SpinProfiler::CLI.run(argv)
  puts "(exit #{code})\n\n"
end

out_dir = ARGV[0] || "tmp/quickstart"
FileUtils.mkdir_p(out_dir)
paths = %w[before.jsonl after.jsonl].map { |name| File.join(out_dir, name) }
out_dir = Dir.mktmpdir("run-", out_dir) if paths.any? { |path| File.exist?(path) || File.symlink?(path) }
before_path = File.join(out_dir, "before.jsonl")
after_path = File.join(out_dir, "after.jsonl")

capture_to(before_path) do |sink, clock|
  record_health(sink, clock)
  record_users_n_plus_one(sink, clock)
end

capture_to(after_path) do |sink, clock|
  record_health(sink, clock)
  record_users_batched(sink, clock)
end

run_step("1. Find expensive endpoints", ["summary", before_path])
run_step(
  "2. Enforce query budgets (before fix)",
  ["check", before_path, "--max-queries", "10", "--route-max-queries", "GET /users=5"]
)
run_step(
  "3. Verify budgets after batching the N+1",
  ["check", after_path, "--max-queries", "10", "--route-max-queries", "GET /users=5"]
)
run_step("4. Compare before and after captures", ["diff", before_path, after_path])
run_step(
  "5. Gate CI against query regressions",
  ["diff", before_path, after_path, "--fail-on-query-increase"]
)
