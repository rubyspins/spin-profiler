# Changelog

## 0.5.1 (2026-12-31)

- The gem's files have no `# frozen_string_literal: true`: run Ruby with `--enable-frozen-string-literal` to freeze string literals, as Spinel does.

## 0.5.0 (2026-12-30)

- Add `spin-profiler diff --explain` (with optional `--max-explain-groups N`, default 10) to attribute query count increases on shared routes from each side's first peak request, grouped by operation and sanitized source (with signed remainder, sample and tie counts, attribution gap totals, and opt-in source hints).
- Add repeatable `spin-profiler diff --require-route 'METHOD ROUTE'` to require at least one complete request on both sides of a comparison, reporting missing routes separately from query regressions without adding a new exit code.
- Add `SpinProfiler.assert_query_growth(sink, sizes:, max_increase: 0)` and the matching `SpinProfiler::Assertions#assert_query_growth` mixin helper (with RBS signatures and CRuby/Spinel parity) to catch query growth across ascending data sizes.
- Harden assertion scopes so unclosed spans, spans straddling scope start, and orphan finishes raise `CaptureError` instead of passing silently.
- Needs Ruby 3.4 or later. Ruby 3.2 has reached the end of its life, and 3.3 does in March 2027.

## 0.4.1 (2026-12-29)

- Warn in text and JSON when `diff` has no shared routes to compare. Exit codes stay unchanged for this warning.
- Warn about corrupt lines, unsupported events and orphan finishes in `summary`. For these captures, `check` and `diff` exit 3 unless `--allow-incomplete` is set. No recognized events still means exit 2.
- Keep rejected `--route-max-queries` values out of error messages.
- Include the quickstart in the gem, preserve existing captures on reruns and print shell-safe commands.

## 0.4.0 (2026-12-29)

- Add `spin-profiler summary` (`SpinProfiler::RouteSummary`) to group complete requests by HTTP method and sanitized route with request counts, median and p95 latency, and maximum non-transaction queries per request (text and JSON).
- Add repeatable `--route-max-queries 'METHOD ROUTE=N'` overrides to `spin-profiler check` with global `--max-queries` fallback.
- Add `spin-profiler diff BEFORE AFTER` (`SpinProfiler::CaptureDiff`) to compare two saved captures and optionally fail CI with `--fail-on-query-increase` while keeping latency advisory and exiting `3` on incomplete comparisons by default.
- Share non-transaction query counting (`QuerySample.app_count` / `RequestReport#app_query_count`) across `check`, `summary`, `diff`, and assertions.
- Rewrite the README with real output and a runnable N+1 quickstart (`examples/quickstart.rb`), and add `docs/ci-and-configuration.md` with CI recipes and troubleshooting.
- String literals are frozen in every file on CRuby too, as they always are on Spinel.

## 0.3.1 (2026-12-28)

- The code is formatted with [spin-lint](https://github.com/rubyspins/spin-lint). The gem's behavior does not change.

## 0.3.0 (2026-12-26)

- `spin-profiler build` reports the time and rounds of Spinel's type analysis (`analysis_ms`,
  `analysis_fixpoint_ms`, `analysis_renarrow_ms`) and can limit it with `--max-analysis-ms`. `--rbs`
  gives Spinel signatures, as `-I` gives it require paths.

## 0.2.4 (2026-12-25)

- Checked with [Spinel 2026.12.22.1](https://github.com/matz/spinel/releases/tag/2026.12.22.1), the official
  release, instead of our fork. The gem's behavior does not change.

## 0.2.3 (2026-12-25)

- The `spin-profiler` command is checked under Spinel: CI compiles it on macOS and Linux
  and compares `report`, `check` and `export` with CRuby on the sample captures. The README
  shows how to build it. The gem's behavior does not change.

## 0.2.2 (2026-12-21)

- RBS signatures in `sig/spin_profiler.rbs` for the portable collector (`Sink`,
  `Collector`, reports, events, diagnostics, `attach`, `detach`, `with_source` and the
  assertions), shipped in the gem. CI validates them with `rbs`, and `bin/check-rbs`
  builds the native examples and the package smoke test with them under Spinel's
  `--strict-rbs` and `-DSP_RBS_CHECK`, compared with CRuby.

## 0.2.1 (2026-12-17)

- Add a Spin package manifest and root loaders for `spin_profiler` and `spin-profiler`. Native consumers can use the collector, assertions and diagnostics without loading the CLI or host-only reports.

## 0.2.0 (2026-12-17)

- Avoid unused Symbol dispatch code when compiling diagnostics alongside Road.
- Measure native Spinel build sizes, dispatch wrappers and compiler timings with `spin-profiler build`.

## 0.1.0 (2026-12-16)

First stable release.

- `spin-profiler export` and `require "spin_profiler/telemetry_export"` write a capture as an offline telemetry envelope. Nothing is sent over the network.
- Tested against the released Spin Road and Spinoff gems.
- Requires Ruby 3.3 or later, the oldest version tested.

## 0.0.4.pre1

First release on RubyGems: collector, reports, `check`, query and N+1 assertions.
