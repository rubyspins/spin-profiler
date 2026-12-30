# Profiling contract v1

Implemented by Spin Road and Spinoff, on CRuby and Spinel. Before 1.0 a minor release may change it; the changelog says so.

## Registration

Each host holds one optional observer, default `nil`, set once at boot.

```ruby
app.observer = sink   # Road app
db.observer  = sink   # each Spinoff database
```

- No gem dependency, no runtime patching, no shared superclass. Hosts call plain methods and never `respond_to?`, `send` or `define_method`. [examples/hosts.rb](https://github.com/rubyspins/spin-profiler/blob/main/examples/hosts.rb) shows the exact call shape.
- Setting an observer calls `hello(host, capabilities)`. `nil` detaches.
- A span's finish goes to the observer that saw its start (the host keeps it in a local). Replacing or detaching mid-request leaves the old sink with a complete span and the new one with none. `Sink#close_open` ends what stays open as `incomplete`.
- The host rescues `StandardError` from every callback and counts it. The application never sees observer errors.
- One sink may serve several hosts: it owns correlation (parent/child) through a per-fiber span stack.

## Callbacks

Arguments are strings and integers only. Never requests, statements, SQL, binds or handles.

| Host | Callback |
|---|---|
| both | `hello(host, capabilities)` |
| Road | `request_start(method, route)` after routing; route is the template, `"(unmatched)"` otherwise |
| Road | `request_finish(status, outcome)` |
| Road | `phase_start(name)`, `phase_finish(outcome)` (filters, handler, render) |
| Spinoff | `query_start(statement, operation, cache, source)` |
| Spinoff | `query_finish(rows, outcome)`; rows is -1 when unknown |
| Spinoff | `transaction_start(depth, source)`, `transaction_finish(outcome)` |

`statement` is a process-local id per cached SQL text. `source` is a project-relative `"file:line"` or `""`.

## Event record

One JSON object per line. `v` is the export schema version, separate from the callback API. Absent values are omitted.

| Field | Meaning |
|---|---|
| `v`, `kind` | `1`; `hello`, or `request`/`phase`/`query`/`transaction` + `.start`/`.finish` |
| `run`, `pid` | run identity and process id |
| `lane`, `span`, `parent` | worker (fiber) number; span id unique within the lane; parent span, 0 for roots |
| `t`, `dur` | integer microseconds since the sink was created (monotonic); `dur` on finish |
| `method`, `route`, `status` | request |
| `name` | phase name, or host and capabilities on `hello` |
| `operation`, `statement`, `rows`, `cache` | query |
| `depth` | transaction nesting |
| `source`, `outcome` | optional location; `ok`, `error`, `rollback`, `halted`, `incomplete`, `unknown` |

Queries and transactions outside a request have parent 0. Unmatched routes and unknown values (`cache:"unknown"`, no `rows`) stay in the trace.

## Allowlist

The sink enforces it, whatever a host passes: method in the HTTP set else `OTHER`; operation in `select insert update delete begin commit rollback savepoint ddl pragma` else `other`; cache `hit miss temporary` else `unknown`; outcome in the list above else `unknown`; route cut at `?`, `#`, `;`, and whitespace, schemes redacted to `(redacted)`, segments with `@`, `=`, credentials, or token prefixes replaced with `:redacted`; phase names restricted to `[A-Za-z0-9._:-]` else `other`; strings printable ASCII, at most 128 characters, no quotes or backslashes; `source` dropped when absolute, containing `..`, schemes, or unsafe characters. No request values, raw paths, SQL, binds, secrets, exception text or absolute filenames are ever recorded. Offline reports re-apply the same allowlist.

## Failure semantics

- **Nesting**: spans nest by lane, including nested request stacks. A finish closes the nearest open span of its kind; spans above it end as `incomplete`. A finish with nothing open counts as an orphan.
- **Isolation**: one lane per fiber on CRuby with mutex synchronization and fiber-local re-entrancy guards; one lane on Spinel (one request at a time). The branch folds away natively, as in Road.
- **Fork**: call `sink.reset_after_fork(run, pid)` in the child (and CRuby also detects PID changes automatically). State is dropped, configuration kept.
- **Callback exceptions**: host rescues and counts. A sink rescues its own errors (`internal_errors`) and unwritable output (`write_errors`).
- **Recursion**: callbacks made while the sink is working on the same lane are skipped and counted.
- **Retention & caps**: O(1) bounded index rings for events (`capacity`), requests (`max_requests`), and standalone traces; caps on spans per request (`max_spans_per_request`), route cardinality (`max_routes`, overflow -> `(other)`), statement cardinality (`max_statements`, overflow -> `-1`), and export size (`max_export_bytes`). Drops stay visible and truncated traces are marked `incomplete`.
- **Opt-in local storage**: `capture_path` is off by default; when set, writes `0600` JSONL with bounded size rotation (`max_file_bytes`, `max_files`) and disables cleanly on unwritable paths.
- **Clock**: injectable (`Clock#now_us`); tests use a fixed step.

## Report, summary, check, and diff schemas (`report_version: 1`, `summary_version: 1`, `check_version: 1`, `diff_version: 1`)

`spin-profiler report --format json` and `Sink#to_report_json` emit `report_version: 1` and `event_schema: 1` with `summary` (counts, orphans, drops), `requests`, and `standalone`. Only observed phases appear (no invented phase times); phase `exclusive_us` and request `queries.duration_us` use exact interval union (`queries.inclusive_us` is also labeled).

`spin-profiler summary --format json` emits `summary_version: 1` and `event_schema: 1` grouping complete requests by `(method, route)` with `requests`, `median_us`, `p95_us`, and `max_queries` (excluding transaction control verbs). Incomplete requests and dropped data are reported separately in `totals`.

`spin-profiler check` and `diff` treat corrupt lines, unsupported records and orphan finishes as incomplete input. With no recognized events, exit 2 takes precedence. The text summary warns about invalid records. JSON exposes `corrupt_lines`, `unsupported_lines` and `orphans`.

`spin-profiler check` emits `check_version: 1` with deterministic per-request query count budgets (`--max-queries` and repeatable `--route-max-queries 'METHOD ROUTE=N'` overrides with global fallback), per-request N+1 grouping by `(statement, source)` (`possible_n_plus_one`, excluding overflow statement IDs `<= 0` and transaction control verbs), separate `repeated_write` and advisory `slow_query` warnings, and bounded cardinality (`max_groups`, `max_warnings`). Exit codes: `0` pass (advisory timing warnings do not fail by default), `1` deterministic violation, `2` usage/missing capture, `3` incomplete/truncated capture. Missing source sites render as `"unavailable"`.

`spin-profiler diff` emits `diff_version: 1` comparing `RouteSummary` metrics from two captures (`before` and `after`). Routes present on only one side are marked `added` or `missing`; shared routes are marked `regressed`, `improved`, or `unchanged` by `max_queries` delta while latency deltas remain advisory. The `warnings` array contains `no_shared_routes` when both captures have recognized events but no complete method and route pair in common. Otherwise the array is empty. Without optional flags, the default payload is unchanged from 0.4.1:

- With `--explain`, regressed route entries in both `routes` and `regressions` gain an `explanation` object (`basis: "first_peak_request"`, `before`/`after` with `max_queries`, `requests`, `peak_ties`, `delta`, capped `changes` array of `{ operation, source, before, after, delta }`, `omitted_groups`, `omitted_delta`, and `attribution_gaps` `{ before_unavailable, after_unavailable }`). Never matches process-local statement IDs across captures or infers SQL identity.
- With `--require-route`, the top-level payload adds `required_routes` (deduplicated `"METHOD ROUTE"` strings in input order) and `coverage_failures` (entries with `method`, `route`, `before_requests`, `after_requests`, `missing_in`: `"before"`, `"after"`, or `"both"`), kept separate from `regressions`.

Exit codes: `0` pass, `1` query increase with `--fail-on-query-increase` or missing route with `--require-route`, `2` usage/unreadable/missing capture, `3` incomplete or truncated comparison (override with `--allow-incomplete`; incomplete requests still cannot satisfy `--require-route`).

## Support matrix

| Case | CRuby 4.0.10 | Spinel |
|---|---|---|
| Typed callbacks, nil default, polymorphic sinks | pass | pass |
| Normalized trace, all scenarios | `test/fixtures/trace.txt` | byte-identical |
| Fiber lanes | pass | single lane by design |
| Fork reset | pass (unit) | not applicable |
| Real Road and Spinoff hooks | `rubyspins/spin-road#47`, `rubyspins/spinoff#27` | `rubyspins/spin-road#47`, `rubyspins/spinoff#27` |

## Notes and open decisions

- Road emits `hello("road", "request,phase")` with automatic phases `around`, `before`, `handler`, `not_found`, `error`, `after`, `session.load`, `session.save`, `nested_request` plus explicit `phase(name)`. Spinoff emits `hello("spinoff", "query,transaction,rows,phase")` with bounded per-database statement IDs (`1..1024`, overflow `0`), cache `hit`/`miss`/`temporary`/`unknown`, and streaming `phase("row")`.
- Whether `hello` capabilities become structured.
- Whether a `request_start` inside an open request should always nest (current collector behavior) or close the outer request as abandoned.
- Source location capture is host-optional; Spinel has no cheap caller location, so it may stay empty natively.
