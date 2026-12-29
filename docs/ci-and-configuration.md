# Configuration, CI recipes, and troubleshooting

## Development boot and configuration

Keep `spin-profiler` out of production by loading it only from an explicit development or test entry point (see [examples/dev_boot.rb](https://github.com/rubyspins/spin-profiler/blob/main/examples/dev_boot.rb)).

```ruby
require "spin_profiler"

sink = SpinProfiler::Collector.new(
  run: "dev",
  report_io: $stderr,               # optional live per-request summary
  capture_path: "tmp/profile.jsonl", # optional 0600 rotating local capture
  max_file_bytes: 5_242_880,         # default 5 MiB per file
  max_files: 3,                      # default 3 rotated files
  capture_source: true,              # opt-in relative file:line on CRuby (default: false)
  app_root: Dir.pwd
)
SpinProfiler.attach(sink, road: app, db: db)
```

For explicit source attribution on both CRuby and native Spinel:

```ruby
SpinProfiler.with_source("app/users.rb:12") do
  # queries executed here carry source="app/users.rb:12"
end
```

For native Spinel builds, use a literal `require "spin_profiler"` (or `require "spin-profiler"`). The Spin package exposes only the portable collector, diagnostics, and assertions without host-only CLI, report, summary, diff, build, or telemetry export code (see [examples/report_native.rb](https://github.com/rubyspins/spin-profiler/blob/main/examples/report_native.rb) and [test/spin_index.rb](https://github.com/rubyspins/spin-profiler/blob/main/test/spin_index.rb)).

## CLI commands

```sh
spin-profiler report [--format text|json] [--pretty] [--max-bytes N] [PATH]
spin-profiler summary [--format text|json] [--pretty] [--max-bytes N] [PATH]
spin-profiler check [options] [PATH]
spin-profiler diff [options] BEFORE AFTER
spin-profiler export [options] [PATH]
spin-profiler build [options] FILE
```

The `spin-profiler` command also compiles with Spinel into a standalone binary that matches CRuby on `report`, `summary`, `check`, `diff`, and `export`:

```sh
"$SPINEL_ROOT/bin/spinel" --strict-require -I lib exe/spin-profiler -o build/spin-profiler
```

## CI recipes

### 1. Global and per-route query budgets

Use `--max-queries` as a global ceiling and repeat `--route-max-queries 'METHOD ROUTE=N'` for routes that need tighter or looser limits. Route overrides match exact `METHOD ROUTE` pairs; non-matching routes fall back to `--max-queries`. Transaction controls (`begin`, `commit`, `rollback`, `savepoint`) are excluded from query counts.

```sh
spin-profiler check tmp/profile.jsonl \
  --max-queries 10 \
  --route-max-queries 'GET /users=5' \
  --route-max-queries 'GET /health=0'
```

Useful `check` flags:

- `--format json --pretty` for machine-readable CI artifacts.
- `--n-plus-one N` (default `3`, `0` disables) and `--min-samples N` (default `1`).
- `--suppress RULE` (`statement:N`, `route:R`, `source:S`, `kind:K`, `operation:O`).
- `--fail-on-slow` and `--fail-on-repeated-write` to promote advisory warnings to exit `1`.
- `--allow-incomplete` to override exit `3` when inspecting partial captures.

### 2. Prevent query regressions against a baseline capture

Compare a baseline capture (`before.jsonl`) with the current branch capture (`after.jsonl`). By default `diff` reports every route change and exits `0`. Pass `--fail-on-query-increase` in CI to fail with exit `1` whenever `max_queries` rises on any route present in both captures:

```sh
spin-profiler diff before.jsonl after.jsonl --fail-on-query-increase
```

- Latency (`median_us`, `p95_us`) is always reported but stays advisory so CI does not flake on noisy runners.
- Routes present on only one side are marked `added` or `missing` and do not trigger `--fail-on-query-increase`.
- If no method and route pair matches, `diff` warns and JSON includes `no_shared_routes` in `warnings`. The warning alone does not fail CI. Check `summary.compared` if your workflow requires overlap.
- Compare similar workloads. Each capture has its own median and p95. A larger sample has more chances to include a high query count, and one request can raise the maximum.
- Incomplete requests or dropped events on either side fail closed with exit `3` unless `--allow-incomplete` is passed.

### 3. Exit codes

| Exit code | `report` / `summary` | `check` | `diff` | `export` | `build` |
|---|---|---|---|---|---|
| `0` | Success | Pass | Pass | Success | Pass |
| `1` | — | Budget or N+1 failure | Query increase (`--fail-on-query-increase`) | — | Build budget exceeded |
| `2` | Usage / unreadable file | Usage / unreadable / empty capture | Usage / unreadable / empty capture | Usage / write error | Usage / build error |
| `3` | — | Incomplete or truncated capture | Incomplete or truncated comparison | Incomplete or truncated export | — |

### 4. Profile a Spinel build (CRuby)

```sh
spin-profiler build -I lib app.rb
spin-profiler build --spinel ./bin/spinel --format json --max-c-bytes 1500000 --max-binary-bytes 4000000 app.rb
```

Compiles once with `--strict-require --jobs=1 --timing` and never runs the binary. The compiler defaults to `$SPINEL_ROOT/bin/spinel`, then `spinel` on `PATH`. Repeat `-I` for require paths and `--rbs` for RBS signature directories.

- `analysis_ms` is the time spent in Spinel's type analysis (`analysis_fixpoint_ms` and `analysis_renarrow_ms`, each with `_rounds`); limit it with `--max-analysis-ms`.
- Prefer byte budgets (`--max-c-bytes`, `--max-binary-bytes`) in shared CI because compile times vary with host load.

## Performance assertions in tests

```ruby
SpinProfiler.assert_queries(sink, max: 3) { ... }
SpinProfiler.assert_no_n_plus_one(sink, threshold: 3) { ... }
```

Or include `SpinProfiler::Assertions` in a test class that defines `profiler_sink`. Disabled (`nil` sink), missing (unattached or detached), and truncated captures raise `SpinProfiler::CaptureError` instead of passing silently.

## Type signatures and verification

RBS signatures in `sig/spin_profiler.rbs` cover the portable collector (`require "spin_profiler"`). The CLI, report, summary, diff, build profiler, and telemetry exporter have no signatures yet.

```sh
bundle exec rake test
bundle exec rbs -I sig validate
bin/lint
SPINEL_ROOT="$SPINEL_ROOT" "$SPINEL_ROOT/bin/spin" test
SPINEL_ROOT="$SPINEL_ROOT" ruby bin/verify-index
SPINEL_ROOT="$SPINEL_ROOT" bin/check-rbs
SPINEL_ROOT="$SPINEL_ROOT" bin/check-cli
```

## Troubleshooting

- **Exit `2` (`status=missing`) on `check` or `diff`**: the capture file had zero valid events. Confirm `SpinProfiler.attach` ran before the requests and `sink.close` (or `SpinProfiler.detach`) flushed the file.
- **Exit `3` (`status=truncated`) on `check` or `diff`**: the capture contains corrupt lines, unsupported events, orphan finishes, open spans or dropped data (for example via `--max-bytes` or ring capacity limits). Call `SpinProfiler.detach` cleanly after requests finish, raise ring/file limits, or pass `--allow-incomplete` when debugging a partial capture.
- **`source=unavailable` in diagnostics**: CRuby caller capture is off by default (`capture_source: true` enables relative paths on CRuby). On Spinel, wrap call sites with `SpinProfiler.with_source("app/file.rb:12")`. Absolute paths and `..` segments are dropped by the allowlist.
- **Query count differs from total SQL statements**: `summary`, `check`, `diff`, and `assert_queries` exclude transaction control statements (`begin`, `commit`, `rollback`, `savepoint`) so transactions do not inflate query budgets.
- **`--route-max-queries` rejected with exit `2`**: pass an exact uppercase HTTP method, sanitized route template, and non-negative integer separated by `=`, e.g. `'GET /users/:id=4'`. Query strings and raw URLs are rejected without printing the supplied rule.
