# Offline telemetry envelope export

`spin-profiler/telemetry_export` maps saved `spin-profiler` JSONL captures (`v: 1`) to deterministic Sentry / `spinel-telemetry` transaction envelopes in a local file.

- **Opt-in only**: not loaded by `require "spin_profiler"`. Load explicitly with `require "spin_profiler/telemetry_export"` or invoke `spin-profiler export`.
- **Offline and zero-dependency**: no network transport, no listener, no `ENV` credential reads, and no runtime dependency on `spinel-telemetry` or `spin-road`.
- **Redacted by construction**: re-applies `SpinProfiler::Sanitize` to every event and ignores arbitrary extra JSON keys (`sql`, `binds`, `headers`, `cookie`, `raw_path`, etc.). Output files are written with `0600` permissions.

## Usage

```sh
spin-profiler export --output tmp/trace.envelope tmp/profile.jsonl
spin-profiler export --output tmp/trace.envelope --summary-json --release v1.0 tmp/profile.jsonl
```

```ruby
require "spin_profiler/telemetry_export"

result = SpinProfiler::TelemetryExport.export_file(
  "tmp/profile.jsonl",
  "tmp/trace.envelope",
  environment: "development",
  release: "v1.0",
  request_id_policy: :omit # :omit (default) | :allow | :trace_id
)
```

## Field mapping

| `spin-profiler` capture (`v: 1`) | Transaction envelope field | Notes |
|---|---|---|
| `request.start` + `request.finish` | 3-line transaction envelope | One envelope per request; standalone events are skipped and counted (`skipped_standalone`). |
| `method`, `route` | `transaction` (`"#{method} #{route}"`), `request.method`, `request.url` | Re-sanitized via `Sanitize.method_ok` and `Sanitize.route_ok`. |
| `route` matched vs `(unmatched)`/`(other)`/`(redacted)` | `transaction_info.source` | `"route"` for templates, `"url"` for unmatched/redacted/other. |
| `t` (monotonic us) + `origin_time` | `start_timestamp`, `timestamp` (`sec.xxxxxx`) | Pure integer microsecond math; zero-duration spans preserve `start_timestamp == timestamp`. |
| `status` + `outcome` | `contexts.trace.status`, `contexts.trace.data["http.response.status_code"]` | Uses Sentry/OpenTelemetry HTTP status mapping for `outcome == "ok"`; non-ok outcomes map to `internal_error`/`cancelled`/`aborted`/`unknown`. |
| Nested `phase` spans | `spans[]` (`op: "app.phase"`, `origin: "auto.phase.spin_profiler"`) | Preserves exact parent/child span links. |
| Nested `query` spans | `spans[]` (`op: "db.sql.query"`, `origin: "auto.db.spinoff"`) | `description` is `"<op> stmt#<id>"` (or `stmt#overflow`); never SQL or binds. Optional sanitized relative `code.filepath`. |
| Nested `transaction` spans | `spans[]` (`op: "db.transaction"`, `origin: "auto.db.spinoff"`) | Records `db.transaction.depth` and optional sanitized relative `code.filepath`. |
| Missing/dropped/incomplete spans | `contexts.trace.data` + child span `status`/`data` | Sets `profiler.incomplete`, `profiler.dropped_spans`, `profiler.abandoned_children`, `profiler.orphaned_start` honestly without inventing times. |
| `request_id` (explicit opt-in) | `tags.request_id` (+ `trace_id` under `:trace_id`) | `:omit` (default) drops all request IDs; `:allow` validates ASCII token <= 64 chars; `:trace_id` derives 32-hex `trace_id` from UUIDs. Captures (`v: 1`) record no request ID yet, so this needs Road to pass it to the hooks. |
| Envelope header `dsn` / `public_key` | Omitted offline by default | If `--dsn` is passed, any secret userinfo component is stripped. |

## Unsupported / excluded cases

- **Standalone (outside-request) queries and transactions**: counted in `skipped_standalone` rather than fabricated into HTTP transactions.
- **SQL text, bind parameters, HTTP headers, cookies, query strings, raw paths, exception text**: never captured or exported.
- **Sampling profiles (`type: "profile"`) and log batches**: out of scope for `v: 1` capture export.
- **Network delivery, retries, background threads, listeners**: out of scope; the caller owns any external upload.

## Adapter vs direct `spinel-telemetry` library

| Aspect | Small self-contained adapter (`spin_profiler/telemetry_export.rb`) | Direct `spinel-telemetry` dependency |
|---|---|---|
| Wire format parity | Byte-for-byte identical to `SpinelTelemetry::Envelope.transaction_envelope` (0.2.0, `32842b263`) | Same format |
| Runtime dependencies | Zero (Ruby stdlib only) | Adds a Spinel-only package (not published on RubyGems; requires `spin` package resolution) |
| Offline mode (no DSN) | Supported natively (`dsn: nil` omits `dsn`/`public_key`) | `SpinelTelemetry::Client` requires a `Dsn` + `Transport` subclass |
| Redaction & byte caps | Built in (`Sanitize`, `max_export_bytes`, `request_id_policy`) | Caller must still implement all redaction, JSONL replay, and byte caps |

**Recommendation**: Keep this small adapter inside `spin-profiler` behind `require "spin_profiler/telemetry_export"` with zero runtime dependencies, and cross-check its golden bytes against `spinel-telemetry` when updating the envelope schema. If adopted in Road, `road profile export` can dispatch directly to `SpinProfiler::CLI.run(["export", ...])` when `spin-profiler` is present in the app bundle.
