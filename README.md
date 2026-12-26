# spin-profiler

Local request and query profiler for [Spin Road](https://github.com/rubyspins/spin-road) and [Spinoff](https://github.com/rubyspins/spinoff). It shows each request's phases and queries, finds N+1 queries, and can fail a test or CI run on them. It records no SQL, bind values, request values or raw paths. Runs on CRuby 3.3+ and compiles with Spinel.

Contract and schema: [docs/events.md](docs/events.md).

## Development boot (opt-in)

Keep `spin-profiler` in the `development` group only. Production stays off by default; nothing attaches or listens implicitly.

```ruby
# Gemfile
group :development do
  gem "spin-profiler"
end
```

Attach explicitly in a development entry point (works with Road alone, Spinoff alone, both, or direct calls):

```ruby
require "spin_profiler"

sink = SpinProfiler::Collector.new(
  run: "dev",
  report_io: $stderr,                   # optional live per-request summary
  capture_path: "tmp/profile.jsonl"     # optional 0600 rotating local capture
)
SpinProfiler.attach(sink, road: app, db: db)

# Detach on shutdown (closes open spans as incomplete and closes capture file):
SpinProfiler.detach(sink, road: app, db: db)
```

To disable: omit the dev entry point (or unset `SPIN_PROFILER` as in [examples/dev_boot.rb](examples/dev_boot.rb)). Production builds do not require `spin_profiler`.

For native Spinel builds, select the dev entry point at build time using literal `require "spin_profiler"` (or `require "spin-profiler"`). The Spinel package exposes the portable collector, diagnostics, and assertions without pulling in host-only reporting, CLI, or telemetry export dependencies (see [examples/report_native.rb](examples/report_native.rb) and [test/spin_index.rb](test/spin_index.rb)).

## CLI report and check

```sh
spin-profiler report tmp/profile.jsonl
spin-profiler report --format json tmp/profile.jsonl
spin-profiler check --max-queries 5 tmp/profile.jsonl
spin-profiler check --format json tmp/profile.jsonl
spin-profiler export --output tmp/trace.envelope tmp/profile.jsonl
```

`check` exit codes: `0` pass (timing warnings are advisory by default), `1` deterministic budget/N+1 failure (or `--fail-on-slow` / `--fail-on-repeated-write`), `2` usage/unreadable/missing capture, `3` incomplete or truncated capture (override with `--allow-incomplete`).

Offline telemetry envelope export is opt-in via `require "spin_profiler/telemetry_export"` or `spin-profiler export` (zero runtime dependencies, `0600` local file output, no network delivery; see [docs/telemetry-export.md](docs/telemetry-export.md)).

The command also compiles with Spinel, into a binary that runs without Ruby. CI checks that `report`, `check` and `export` match CRuby on the sample captures. From a checkout:

```sh
"$SPINEL_ROOT/bin/spinel" --strict-require -I lib exe/spin-profiler -o build/spin-profiler
```

## Profile a Spinel build (CRuby)

```sh
spin-profiler build -I lib app.rb
spin-profiler build --spinel ./bin/spinel --format json --max-c-bytes 1500000 --max-cc-ms 6000 app.rb
```

Compiles once with `--strict-require --jobs=1 --timing` and never runs the binary. The compiler defaults to `$SPINEL_ROOT/bin/spinel`, then `spinel` on PATH. Repeat `-I` for dependencies and `--rbs` for signatures. The command uses Spinel's `SPINEL_SKIP_BUILD_IF` hook to copy the generated C into a private temporary directory, removed with the binary after measurement.

`analysis_ms` is the time Spinel spent finding types, most of a large program's build. `analysis_fixpoint_ms` and `analysis_renarrow_ms` are its two repeated parts, each with its `_rounds`. Limit it with `--max-analysis-ms`. To see which of the compiler's functions take that time, sample the compiler with the system's profiler (`sample` on macOS, `perf` on Linux).

Compare `c_bytes` (excluding `#line`), `binary_bytes`, `codegen_program_ms` and `cc_total_ms` on the same machine. Counts of built-in wrappers and Method thunks use Spinel's generated function names and can change between revisions. Budgets are optional. Use `--max-binary-bytes` to limit linked size. Exit codes are 0 for success, 1 for exceeded budgets and 2 for usage or measurement errors. Prefer byte limits in shared CI because timings vary with load.

## Performance assertions (opt-in)

```ruby
SpinProfiler.assert_queries(sink, max: 3) { ... }
SpinProfiler.assert_no_n_plus_one(sink, threshold: 3) { ... }
```

Disabled (`nil` sink), missing (unattached/detached), and truncated captures raise `SpinProfiler::CaptureError` instead of passing silently. Enable relative project source attribution on CRuby with `capture_source: true` (off by default), or pass explicit labels with `SpinProfiler.with_source("app/file.rb:12") { ... }` on both CRuby and native.

## Type signatures

The gem ships RBS signatures in `sig/spin_profiler.rbs` for the portable collector that
`require "spin_profiler"` loads: `Sink` and `Collector`, the reports and events,
diagnostics, `attach`, `detach`, `with_source` and the assertions. The observer
callbacks take untyped arguments, since the sink sanitizes whatever a host passes. The
CLI, the report renderer, build profiles and telemetry export have no signatures yet.
Editors and type checkers that read RBS pick them up from the installed gem, and
`rbs -I sig validate` checks them.

Spinel can take them too (`--rbs`). It trusts a signature and emits native code from it,
so pass `--strict-rbs` with it, which refuses a build where the code contradicts or
silently drops a signature. `bin/check-rbs` builds the native examples that way and
compares them with CRuby.

## Verify

```sh
bundle exec rake test
"$SPINEL_ROOT/bin/spin" test
SPINEL_ROOT="$SPINEL_ROOT" ruby bin/verify-index
SPINEL_ROOT="$SPINEL_ROOT" bin/check-rbs     # the native examples built with sig/
SPINEL_ROOT="$SPINEL_ROOT" bin/check-cli     # the spin-profiler command, native and CRuby
"$SPINEL_ROOT/bin/spinel" --strict-require examples/observer.rb -o build/observer && build/observer
"$SPINEL_ROOT/bin/spinel" --strict-require -I lib examples/report_native.rb -o build/report_native && build/report_native
"$SPINEL_ROOT/bin/spinel" --strict-require -I lib examples/diagnostics_native.rb -o build/diagnostics_native && build/diagnostics_native
```

`rdoc --server` previews the API reference at http://localhost:4000 (RDoc 8.1 or later). The released one is at https://rubyspins.org/api/spin-profiler/.
