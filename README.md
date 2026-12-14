# spin-profiler

Experimental local request and query profiler for Road and Spinoff. Private prototype: not published.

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

For native Spinel builds, select the dev entry point at build time using literal `require "spin_profiler"` (see [examples/report_native.rb](examples/report_native.rb)).

## CLI report (CRuby)

```sh
spin-profiler report tmp/profile.jsonl
spin-profiler report --format json tmp/profile.jsonl
```

## Verify

```sh
bundle exec rake test
"$SPINEL_ROOT/bin/spinel" --strict-require examples/observer.rb -o build/observer && build/observer
"$SPINEL_ROOT/bin/spinel" --strict-require -I lib examples/report_native.rb -o build/report_native && build/report_native
```
