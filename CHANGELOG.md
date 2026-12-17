# Changelog

## Unreleased

- Add root `spin.toml`, `spin_profiler.rb`, `spin-profiler.rb`, and `test/spin_index.rb` for `spin-index` package consumers while keeping host-only reporting, CLI, build profiling, and telemetry export isolated from native initialization.
- Avoid unused Symbol dispatch code when compiling diagnostics alongside Road.
- Measure native Spinel build sizes, dispatch wrappers and compiler timings with `spin-profiler build`.

## 0.1.0 (2026-12-16)

First stable release.

- `spin-profiler export` and `require "spin_profiler/telemetry_export"` write a capture as an offline telemetry envelope. Nothing is sent over the network.
- Tested against the released Spin Road and Spinoff gems.
- Requires Ruby 3.3 or later, the oldest version tested.

## 0.0.4.pre1

First release on RubyGems: collector, reports, `check`, query and N+1 assertions.
