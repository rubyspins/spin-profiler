# Profiling contract v1 (proposal)

Status: proposal, proven to compile on CRuby 4.0.10 and Spinel (`2cee0d0120`). Names are not stable until the Road and Spinoff owners review them.

## Registration

Each host holds one optional observer, default `nil`, set once at boot.

```ruby
app.observer = sink   # Road app
db.observer  = sink   # each Spinoff database
```

- No gem dependency, no runtime patching, no shared superclass. Hosts call plain methods and never `respond_to?`, `send` or `define_method`. [examples/hosts.rb](../examples/hosts.rb) shows the exact call shape.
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

The sink enforces it, whatever a host passes: method in the HTTP set else `OTHER`; operation in `select insert update delete begin commit rollback savepoint ddl pragma` else `other`; cache `hit miss temporary` else `unknown`; outcome in the list above else `unknown`; route cut at `?` and `#`; strings printable ASCII, at most 128 characters, no quotes or backslashes; `source` dropped when absolute or containing `..`. No request values, raw paths, SQL, binds, secrets, exception text or absolute filenames are ever recorded.

## Failure semantics

- **Nesting**: spans nest by lane. A finish closes the nearest open span of its kind; spans above it end as `incomplete`. A finish with nothing open counts as an orphan.
- **Isolation**: one lane per fiber on CRuby, one lane on Spinel (one request at a time). The branch folds away natively, as in Road.
- **Fork**: call `sink.reset_after_fork(run, pid)` in the child. State is dropped, configuration kept.
- **Callback exceptions**: host rescues and counts. A sink rescues its own errors (`internal_errors`).
- **Recursion**: callbacks made while the sink is working (for example it writes to an instrumented database) are skipped and counted.
- **Retention**: bounded ring. The oldest events drop and `dropped` stays visible.
- **Clock**: injectable (`Clock#now_us`); tests use a fixed step.

## Support matrix

| Case | CRuby 4.0.10 | Spinel |
|---|---|---|
| Typed callbacks, nil default, polymorphic sinks | pass | pass |
| Normalized trace, all scenarios | `test/fixtures/trace.txt` | byte-identical |
| Fiber lanes | pass | single lane by design |
| Fork reset | pass (unit) | not applicable |
| Real Road and Spinoff hooks | tasks 15, 16 | tasks 15, 16 |

## Open decisions

- Phase names Road will emit and where (task 15). Statement-id assignment and cache outcome mapping in Spinoff (task 16).
- Whether `hello` capabilities become structured.
- Ring buffer uses `Array#shift`, O(capacity); use an index ring if profiling shows it.
- Source location capture is host-optional; Spinel has no cheap caller location, so it may stay empty natively.
