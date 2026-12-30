# spin-profiler

Find expensive endpoints, catch N+1 queries, enforce per-route query budgets, and prevent query regressions in CI for [Spin Road](https://github.com/rubyspins/spin-road) and [Spinoff](https://github.com/rubyspins/spinoff). It also measures native Spinel build size and compile time.

```text
METHOD  ROUTE    REQUESTS   MEDIAN      P95  MAX QUERIES
GET     /users          1  10600us  10600us            6
GET     /health         1     80us     80us            0
[spin-profiler] summary: routes=2 requests=2 incomplete=0 dropped=0
```

## Quickstart

Keep `spin-profiler` in the `development` and `test` groups only. Nothing attaches implicitly in production.

```ruby
# Gemfile
group :development, :test do
  gem "spin-profiler"
end
```

Run the walkthrough from your app with Bundler. It simulates the queries and timings without a database or server.

```sh
bundle exec ruby "$(bundle show spin-profiler)/examples/quickstart.rb"
```

From a source checkout, run `ruby -Ilib examples/quickstart.rb`. The demo records an N+1 on `GET /users` and the batched fix in `tmp/quickstart/`. If either file exists, it uses a fresh subdirectory. To repeat the steps, use the paths printed by the demo or run these commands from the capture directory.

```sh
# 1. Find expensive endpoints
spin-profiler summary before.jsonl

# 2. Enforce query budgets and detect N+1 loops (fails before the fix)
spin-profiler check before.jsonl \
  --max-queries 10 \
  --route-max-queries 'GET /users=5'
```

Output before batching the loop:

```text
[spin-profiler] FAIL query_budget GET /users actual=6 max=5 | Reduce query count to at most 5 for GET /users.
[spin-profiler] FAIL possible_n_plus_one GET /users stmt=#2 op=select source=app/users.rb:12 count=5 total=10000us max=2000us threshold=3 | Possible N+1 query: batch with WHERE id IN (...), JOIN, or eager loading.
[spin-profiler] check: status=fail requests=2 failures=2 advisory=0 incomplete=0 dropped=0
```

After replacing the 5 per-user reads with one batched `WHERE user_id IN (...)` query:

```sh
# 3. Budgets pass
spin-profiler check after.jsonl \
  --max-queries 10 \
  --route-max-queries 'GET /users=5'

# 4. Measure the improvement and enforce route coverage in CI
spin-profiler diff before.jsonl after.jsonl \
  --fail-on-query-increase \
  --require-route 'GET /users' \
  --require-route 'GET /health'

# 5. Explain where extra queries came from when a route regresses
spin-profiler diff after.jsonl before.jsonl --explain
```

If no HTTP method and route appear in both captures, `diff` warns that it could not check for regressions. This warning alone leaves the exit code unchanged.

Output of `diff --explain` on a regressed route:

```text
STATUS     METHOD  ROUTE    REQUESTS             MEDIAN                P95  MAX QUERIES
regressed  GET     /users     1 -> 1  1500us -> 10600us  1500us -> 10600us  2 -> 6 (+4)
unchanged  GET     /health    1 -> 1       80us -> 80us       80us -> 80us   0 -> 0 (0)
Explanations (first peak request per side; examples only; different inputs or moved lines can change attribution):
GET /users  max queries 2 -> 6 (+4)  requests 1 -> 1  peak ties 1 -> 1
  +5  select  app/users.rb:12  0 -> 5
  -1  select  app/users.rb:14  1 -> 0
[spin-profiler] diff: status=pass compared=2 regressed=1 improved=0 unchanged=1 added=0 missing=0 incomplete=0/0 dropped=0/0
```

## Attach to your app

Attach explicitly in a development entry point (works with Road alone, Spinoff alone, both, or direct calls):

```ruby
require "spin_profiler"

sink = SpinProfiler::Collector.new(
  run: "dev",
  report_io: $stderr,
  capture_path: "tmp/profile.jsonl"
)
SpinProfiler.attach(sink, road: app, db: db)

# On shutdown: closes open spans as incomplete and closes the capture file.
SpinProfiler.detach(sink, road: app, db: db)
```

In tests, opt into deterministic block assertions (including query growth across data sizes):

```ruby
SpinProfiler.assert_queries(sink, max: 3) { ... }
SpinProfiler.assert_no_n_plus_one(sink, threshold: 3) { ... }
SpinProfiler.assert_query_growth(sink, sizes: [1, 10, 100], max_increase: 0) { |n| load_users(n) }
```

## Privacy, limitations, and compatibility

- **Privacy**: never records SQL text, bind values, request parameters, headers, cookies, exception text, or raw paths. Route templates and source labels pass a strict allowlist; local capture and export files use `0600` permissions; nothing is sent over the network.
- **Limitations**: latency checks and `diff` latency deltas are advisory by default because CI timings vary with load; incomplete or truncated captures exit `3` in `check` and `diff` instead of passing silently; Spinel builds use a single lane and do not capture caller locations automatically (pass `SpinProfiler.with_source` for explicit labels).
- **Compatibility**: runs on CRuby 3.4+ and compiles with Spinel (including the `spin-profiler` CLI binary). Ships RBS signatures in `sig/spin_profiler.rbs` for the portable collector (`require "spin_profiler"`).

## Guides

- [Configuration, CI recipes, and troubleshooting](docs/ci-and-configuration.md) — `Collector` options, `check` and `diff` CI gates, exit codes, Spinel `build` profiling, assertions, and common issues.
- [Profiling contract and schemas](docs/events.md) — observer callbacks, event JSONL schema (`v: 1`), allowlist rules, and report/summary/check/diff JSON schemas.
- [Offline telemetry export](docs/telemetry-export.md) — opt-in Sentry / `spinel-telemetry` transaction envelope export (`spin-profiler export`).

API reference: https://rubyspins.org/api/spin-profiler/ (or preview locally with `rdoc --server`).
