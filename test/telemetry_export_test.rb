# frozen_string_literal: true

if RUBY_ENGINE == "spinel"
  puts "CRuby minitest (run bundle exec rake test)"
  exit 77
else
require "minitest/autorun"
require "json"
require "open3"
require "stringio"
require "tmpdir"
require "rbconfig"
require_relative "../lib/spin_profiler/telemetry_export"
require_relative "../lib/spin_profiler/cli"

class TelemetryExportTest < Minitest::Test
  DESK_FIXTURE = File.expand_path("fixtures/desk_trace.jsonl", __dir__)
  LIB = File.expand_path("../lib", __dir__)

  ORIGIN = Time.utc(2026, 11, 11, 12, 0, 0)
  SENT_AT = Time.utc(2026, 11, 11, 12, 0, 2)

  def fixed_clock(time = SENT_AT)
    -> { time }
  end

  def fixed_ids
    SpinProfiler::TelemetryExport::SequenceIdGenerator.new(
      event_prefix: "e", trace_prefix: "1", span_prefix: "a"
    )
  end

  def parse_envelopes(payload)
    lines = payload.split("\n")
    assert_equal 0, lines.length % 3, "envelope stream must be 3 lines per envelope"
    envelopes = []
    i = 0
    while i < lines.length
      head = JSON.parse(lines[i])
      item_head = JSON.parse(lines[i + 1])
      body_raw = lines[i + 2]
      assert_equal "transaction", item_head["type"]
      assert_equal "application/json", item_head["content_type"]
      assert_equal body_raw.bytesize, item_head["length"], "item length must equal exact UTF-8 byte length"
      envelopes << [head, item_head, JSON.parse(body_raw), body_raw]
      i += 3
    end
    envelopes
  end

  def test_opt_in_require_does_not_load_by_default_and_needs_no_road
    out, err, status = Open3.capture3(
      RbConfig.ruby, "-I", LIB, "-e",
      'require "spin_profiler"; puts defined?(SpinProfiler::TelemetryExport).nil?; puts defined?(Road).nil?'
    )
    assert status.success?, err
    assert_equal "true\ntrue\n", out

    out2, err2, status2 = Open3.capture3(
      RbConfig.ruby, "-I", LIB, "-e",
      'require "spin_profiler/telemetry_export"; puts defined?(SpinProfiler::TelemetryExport) == "constant"; puts defined?(Road).nil?'
    )
    assert status2.success?, err2
    assert_equal "true\ntrue\n", out2
  end

  def test_golden_bytes_and_nested_spans_on_desk_fixture
    result = SpinProfiler::TelemetryExport.from_file(
      DESK_FIXTURE,
      environment: "production",
      release: "v1.4.0",
      dsn: "https://pub:secret-ignored@collector.example/42",
      origin_time: ORIGIN,
      clock: fixed_clock,
      id_generator: fixed_ids
    )

    assert_equal 3, result.request_count
    assert_equal 3, result.exported_count
    assert_equal 0, result.incomplete_count
    assert_equal 1, result.skipped_standalone
    assert_equal 0, result.total_dropped
    refute result.truncated?
    refute_includes result.payload, "secret-ignored"

    envelopes = parse_envelopes(result.payload)
    assert_equal 3, envelopes.length

    # Exact golden byte comparison for the first transaction (GET /workshops with filters, handler->query, render).
    expected_head0 = '{"event_id":"e0000000000000000000000000000001","sent_at":"2026-11-11T12:00:02.000Z",' \
                     '"dsn":"https://pub@collector.example/42","trace":{"trace_id":"10000000000000000000000000000001",' \
                     '"public_key":"pub","environment":"production","release":"v1.4.0","transaction":"GET /workshops","sampled":"true"}}'
    expected_body0 = '{"event_id":"e0000000000000000000000000000001","type":"transaction","platform":"ruby",' \
                     '"timestamp":1794398400.000710,"start_timestamp":1794398400.000100,' \
                     '"environment":"production","release":"v1.4.0","transaction":"GET /workshops",' \
                     '"transaction_info":{"source":"route"},' \
                     '"contexts":{"trace":{"trace_id":"10000000000000000000000000000001","span_id":"a000000000000001",' \
                     '"op":"http.server","status":"ok","origin":"auto.http.spin_profiler",' \
                     '"data":{"http.response.status_code":200}}},' \
                     '"request":{"method":"GET","url":"/workshops"},' \
                     '"spans":[' \
                     '{"trace_id":"10000000000000000000000000000001","span_id":"a000000000000002","parent_span_id":"a000000000000001",' \
                     '"start_timestamp":1794398400.000115,"timestamp":1794398400.000140,"description":"filters","op":"app.phase",' \
                     '"status":"ok","origin":"auto.phase.spin_profiler","data":{"profiler.phase":"filters"}},' \
                     '{"trace_id":"10000000000000000000000000000001","span_id":"a000000000000004","parent_span_id":"a000000000000003",' \
                     '"start_timestamp":1794398400.000160,"timestamp":1794398400.000410,"description":"select stmt#1","op":"db.sql.query",' \
                     '"status":"ok","origin":"auto.db.spinoff","data":{"db.operation":"select","db.statement_id":1,"db.cache":"miss","db.rows":12,"code.filepath":"road/desk.rb:42"}},' \
                     '{"trace_id":"10000000000000000000000000000001","span_id":"a000000000000003","parent_span_id":"a000000000000001",' \
                     '"start_timestamp":1794398400.000150,"timestamp":1794398400.000520,"description":"handler","op":"app.phase",' \
                     '"status":"ok","origin":"auto.phase.spin_profiler","data":{"profiler.phase":"handler"}},' \
                     '{"trace_id":"10000000000000000000000000000001","span_id":"a000000000000005","parent_span_id":"a000000000000001",' \
                     '"start_timestamp":1794398400.000530,"timestamp":1794398400.000690,"description":"render","op":"app.phase",' \
                     '"status":"ok","origin":"auto.phase.spin_profiler","data":{"profiler.phase":"render"}}]}'
    expected_env0 = "#{expected_head0}\n{\"type\":\"transaction\",\"content_type\":\"application/json\",\"length\":#{expected_body0.bytesize}}\n#{expected_body0}\n"

    assert_equal expected_env0, result.envelopes[0]

    # Second transaction preserves nested handler -> transaction -> two queries hierarchy.
    tx1 = envelopes[1][2]
    assert_equal "POST /workshops/:id/bookings", tx1["transaction"]
    assert_equal "route", tx1["transaction_info"]["source"]
    assert_equal 4, tx1["spans"].length
    handler_span = tx1["spans"].find { |s| s["op"] == "app.phase" && s["description"] == "handler" }
    db_tx_span = tx1["spans"].find { |s| s["op"] == "db.transaction" }
    q_spans = tx1["spans"].select { |s| s["op"] == "db.sql.query" }
    assert_equal tx1["contexts"]["trace"]["span_id"], handler_span["parent_span_id"]
    assert_equal handler_span["span_id"], db_tx_span["parent_span_id"]
    assert_equal 2, q_spans.length
    q_spans.each { |q| assert_equal db_tx_span["span_id"], q["parent_span_id"] }

    # Third transaction: unmatched route maps source to "url" and HTTP 404 to "not_found".
    tx2 = envelopes[2][2]
    assert_equal "GET (unmatched)", tx2["transaction"]
    assert_equal "url", tx2["transaction_info"]["source"]
    assert_equal "not_found", tx2["contexts"]["trace"]["status"]
    assert_equal [], tx2["spans"]
  end

  def test_offline_default_omits_dsn_and_public_key
    jsonl = <<~JSONL
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":10,"method":"GET","route":"/ping"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":25,"dur":15,"method":"GET","route":"/ping","status":200,"outcome":"ok"}
    JSONL

    result = SpinProfiler::TelemetryExport.from_jsonl(
      jsonl, origin_time: ORIGIN, clock: fixed_clock, id_generator: fixed_ids
    )
    envelopes = parse_envelopes(result.payload)
    head = envelopes[0][0]
    refute head.key?("dsn")
    refute head["trace"].key?("public_key")
    assert_equal "development", head["trace"]["environment"]
  end

  def test_unicode_byte_lengths_and_invalid_utf8_quoting
    jsonl = <<~JSONL
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":10,"method":"GET","route":"/items/:id"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":20,"dur":10,"method":"GET","route":"/items/:id","status":200,"outcome":"ok"}
    JSONL

    result = SpinProfiler::TelemetryExport.from_jsonl(
      jsonl,
      environment: "staging-café",
      release: "v1.0-東京",
      origin_time: ORIGIN,
      clock: fixed_clock,
      id_generator: fixed_ids
    )
    envelopes = parse_envelopes(result.payload)
    _, item_head, body, body_raw = envelopes[0]
    assert_equal "staging-café", body["environment"]
    assert_equal "v1.0-東京", body["release"]
    assert_operator body_raw.bytesize, :>, body_raw.length
    assert_equal body_raw.bytesize, item_head["length"]

    # Invalid UTF-8 bytes are safely replaced with U+FFFD without raising.
    bad = (+"a\xFFb").force_encoding(Encoding::ASCII_8BIT)
    assert_equal '"a\ufffdb"', SpinProfiler::TelemetryExport::JsonEncoder.quote_text(bad)
  end

  def test_zero_duration_spans_preserved_accurately
    jsonl = <<~JSONL
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":100,"method":"GET","route":"/fast"}
      {"v":1,"kind":"query.start","run":"r","pid":1,"lane":1,"span":2,"parent":1,"t":100,"operation":"select","statement":5,"cache":"hit"}
      {"v":1,"kind":"query.finish","run":"r","pid":1,"lane":1,"span":2,"parent":1,"t":100,"dur":0,"operation":"select","statement":5,"rows":0,"cache":"hit","outcome":"ok"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":100,"dur":0,"method":"GET","route":"/fast","status":204,"outcome":"ok"}
    JSONL

    result = SpinProfiler::TelemetryExport.from_jsonl(
      jsonl, origin_time: ORIGIN, clock: fixed_clock, id_generator: fixed_ids
    )
    envelopes = parse_envelopes(result.payload)
    body = envelopes[0][2]
    raw = envelopes[0][3]
    assert_includes raw, '"timestamp":1794398400.000100,"start_timestamp":1794398400.000100'
    assert_equal "ok", body["contexts"]["trace"]["status"]
    assert_equal 1, body["spans"].length
    assert_includes raw, '"start_timestamp":1794398400.000100,"timestamp":1794398400.000100'
    assert_equal 0, body["spans"][0]["data"]["db.rows"]
  end

  def test_incomplete_abandoned_orphaned_and_dropped_spans_preserved_honestly
    jsonl = <<~JSONL
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":10,"method":"GET","route":"/abandoned"}
      {"v":1,"kind":"query.start","run":"r","pid":1,"lane":1,"span":2,"parent":1,"t":20,"operation":"select","statement":1,"cache":"miss"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":80,"dur":70,"method":"GET","route":"/abandoned","status":500,"outcome":"error"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":99,"parent":0,"t":100,"dur":45,"method":"GET","route":"/rotated","status":200,"outcome":"ok"}
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":2,"span":1,"parent":0,"t":200,"method":"POST","route":"/crashed"}
      {"v":1,"kind":"query.start","run":"r","pid":1,"lane":2,"span":2,"parent":1,"t":210,"operation":"insert","statement":0,"cache":"unknown"}
      {"v":1,"kind":"query.finish","run":"r","pid":1,"lane":2,"span":2,"parent":1,"t":225,"dur":15,"operation":"insert","statement":0,"rows":-1,"cache":"unknown","outcome":"ok"}
      {"v":1,"kind":"query.start","run":"r","pid":1,"lane":2,"span":3,"parent":1,"t":230,"operation":"select","statement":7,"cache":"hit"}
      {"v":1,"kind":"query.finish","run":"r","pid":1,"lane":2,"span":3,"parent":1,"t":240,"dur":10,"operation":"select","statement":7,"rows":1,"cache":"hit","outcome":"ok"}
    JSONL

    result = SpinProfiler::TelemetryExport.from_jsonl(
      jsonl,
      max_spans_per_request: 1,
      origin_time: ORIGIN,
      clock: fixed_clock,
      id_generator: fixed_ids
    )

    assert_equal 3, result.request_count
    assert_equal 3, result.incomplete_count
    assert_equal 1, result.orphans
    assert_equal 1, result.dropped_spans
    assert result.truncated?

    envelopes = parse_envelopes(result.payload)

    # 1. Request whose child query was abandoned when request finished.
    abandoned = envelopes[0][2]
    assert_equal true, abandoned["contexts"]["trace"]["data"]["profiler.incomplete"]
    assert_equal 1, abandoned["contexts"]["trace"]["data"]["profiler.abandoned_children"]
    assert_equal "internal_error", abandoned["contexts"]["trace"]["status"]
    assert_equal 1, abandoned["spans"].length
    assert_equal "aborted", abandoned["spans"][0]["status"]
    assert_equal true, abandoned["spans"][0]["data"]["profiler.incomplete"]

    # 2. Orphaned request.finish (missing start).
    rotated = envelopes[1][2]
    assert_equal true, rotated["contexts"]["trace"]["data"]["profiler.incomplete"]
    assert_equal true, rotated["contexts"]["trace"]["data"]["profiler.orphaned_start"]
    assert_equal [], rotated["spans"]

    # 3. Unclosed request at EOF + capped child span (stmt#0 overflow preserved honestly).
    crashed = envelopes[2][2]
    assert_equal true, crashed["contexts"]["trace"]["data"]["profiler.incomplete"]
    assert_equal 1, crashed["contexts"]["trace"]["data"]["profiler.dropped_spans"]
    assert_equal "aborted", crashed["contexts"]["trace"]["status"]
    assert_equal 1, crashed["spans"].length
    assert_equal "insert stmt#overflow", crashed["spans"][0]["description"]
    refute crashed["spans"][0]["data"].key?("db.statement_id")
    refute crashed["spans"][0]["data"].key?("db.rows")
  end

  def test_capped_output_never_emits_partial_envelope
    full = SpinProfiler::TelemetryExport.from_file(
      DESK_FIXTURE, origin_time: ORIGIN, clock: fixed_clock, id_generator: fixed_ids
    )
    cap = full.envelopes[0].bytesize + 50 # fits envelope 0, cannot fit envelope 1

    capped = SpinProfiler::TelemetryExport.from_file(
      DESK_FIXTURE,
      max_export_bytes: cap,
      origin_time: ORIGIN,
      clock: fixed_clock,
      id_generator: fixed_ids
    )

    assert capped.truncated?
    assert_equal 3, capped.request_count
    assert_equal 1, capped.exported_count
    assert_equal 2, capped.dropped_envelopes
    assert_operator capped.bytes, :<=, cap
    assert_equal full.envelopes[0], capped.payload
    parse_envelopes(capped.payload)
  end

  def test_redacts_sql_binds_headers_secrets_and_raw_paths
    tainted = <<~JSONL
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":10,"method":"GET","route":"/users/alice@example.com/sk_live_secret999?token=QUERY-CANARY","raw_path":"/secret/raw","headers":{"Authorization":"Bearer HEADER-CANARY","Cookie":"sid=COOKIE-CANARY"},"request_id":"req-should-stay-hidden"}
      {"v":1,"kind":"query.start","run":"r","pid":1,"lane":1,"span":2,"parent":1,"t":20,"operation":"select","statement":1,"cache":"miss","source":"/Users/alice/app/secret.rb:12","sql":"SELECT password_hash FROM users WHERE email = ?","binds":["BIND-CANARY"]}
      {"v":1,"kind":"query.finish","run":"r","pid":1,"lane":1,"span":2,"parent":1,"t":40,"dur":20,"operation":"select","statement":1,"rows":1,"cache":"miss","source":"../etc/passwd:1","outcome":"ok","sql":"SELECT secret","binds":["BIND-CANARY-2"]}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":60,"dur":50,"method":"GET","route":"/users/alice@example.com/sk_live_secret999?token=QUERY-CANARY","status":200,"outcome":"ok"}
    JSONL

    result = SpinProfiler::TelemetryExport.from_jsonl(
      tainted,
      dsn: "https://pub:DSN-SECRET-CANARY@h.example/1",
      origin_time: ORIGIN,
      clock: fixed_clock,
      id_generator: fixed_ids
    )

    payload = result.payload
    [
      "SELECT", "password_hash", "BIND-CANARY", "HEADER-CANARY", "COOKIE-CANARY",
      "QUERY-CANARY", "alice@example.com", "sk_live_secret999", "/Users/alice",
      "etc/passwd", "/secret/raw", "DSN-SECRET-CANARY", "req-should-stay-hidden"
    ].each do |canary|
      refute_includes payload, canary, "exported envelope must never contain #{canary}"
    end

    tx = parse_envelopes(payload)[0][2]
    assert_equal "GET /users/:redacted/:redacted", tx["transaction"]
    assert_equal "/users/:redacted/:redacted", tx["request"]["url"]
    refute tx.key?("tags")
    refute tx["spans"][0]["data"].key?("code.filepath")
  end

  def test_request_id_policies_omit_allow_and_trace_id
    uuid = "3F2A9C1E-6C1D-4F0B-9A52-0D1E2F3A4B5C"
    jsonl = <<~JSONL
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":10,"method":"GET","route":"/a","request_id":"#{uuid}"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":20,"dur":10,"method":"GET","route":"/a","status":200,"outcome":"ok"}
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":2,"parent":0,"t":30,"method":"GET","route":"/b","request_id":"sk_live_leaked_token"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":2,"parent":0,"t":40,"dur":10,"method":"GET","route":"/b","status":200,"outcome":"ok"}
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":3,"parent":0,"t":50,"method":"GET","route":"/c"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":3,"parent":0,"t":60,"dur":10,"method":"GET","route":"/c","status":200,"outcome":"ok"}
    JSONL

    # Default :omit carries no request_id at all.
    omitted = SpinProfiler::TelemetryExport.from_jsonl(jsonl, origin_time: ORIGIN, clock: fixed_clock, id_generator: fixed_ids)
    refute_includes omitted.payload, uuid
    assert_equal 0, omitted.rejected_request_ids

    # :allow keeps valid request_id tag, uses resolver for span 3, drops token-like ID for span 2.
    allowed = SpinProfiler::TelemetryExport.from_jsonl(
      jsonl,
      request_id_policy: :allow,
      request_id_resolver: { 3 => "req-42" },
      origin_time: ORIGIN,
      clock: fixed_clock,
      id_generator: fixed_ids
    )
    assert_equal 1, allowed.rejected_request_ids
    refute_includes allowed.payload, "sk_live_leaked_token"
    envs = parse_envelopes(allowed.payload)
    assert_equal uuid, envs[0][2]["tags"]["request_id"]
    assert_equal "10000000000000000000000000000001", envs[0][2]["contexts"]["trace"]["trace_id"]
    refute envs[1][2].key?("tags")
    assert_equal "req-42", envs[2][2]["tags"]["request_id"]

    # :trace_id also derives 32-hex lowercase trace_id from UUID request_ids.
    traced = SpinProfiler::TelemetryExport.from_jsonl(
      jsonl,
      request_id_policy: :trace_id,
      request_id_resolver: { 3 => "req-42" },
      origin_time: ORIGIN,
      clock: fixed_clock,
      id_generator: fixed_ids
    )
    tenvs = parse_envelopes(traced.payload)
    assert_equal "3f2a9c1e6c1d4f0b9a520d1e2f3a4b5c", tenvs[0][0]["trace"]["trace_id"]
    assert_equal "3f2a9c1e6c1d4f0b9a520d1e2f3a4b5c", tenvs[0][2]["contexts"]["trace"]["trace_id"]
    assert_equal uuid, tenvs[0][2]["tags"]["request_id"]
    # Non-UUID request_id keeps generated trace_id while preserving tags.request_id.
    assert_equal "req-42", tenvs[2][2]["tags"]["request_id"]
    assert_match(/\A[0-9a-f]{32}\z/, tenvs[2][2]["contexts"]["trace"]["trace_id"])
  end

  def test_nested_requests_share_trace_id_and_link_parent_span
    jsonl = <<~JSONL
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":10,"method":"GET","route":"/outer"}
      {"v":1,"kind":"request.start","run":"r","pid":1,"lane":1,"span":2,"parent":1,"t":20,"method":"GET","route":"/inner"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":2,"parent":1,"t":40,"dur":20,"method":"GET","route":"/inner","status":200,"outcome":"ok"}
      {"v":1,"kind":"request.finish","run":"r","pid":1,"lane":1,"span":1,"parent":0,"t":60,"dur":50,"method":"GET","route":"/outer","status":200,"outcome":"ok"}
    JSONL

    result = SpinProfiler::TelemetryExport.from_jsonl(jsonl, origin_time: ORIGIN, clock: fixed_clock, id_generator: fixed_ids)
    envs = parse_envelopes(result.payload)
    inner = envs[0][2]
    outer = envs[1][2]
    assert_equal outer["contexts"]["trace"]["trace_id"], inner["contexts"]["trace"]["trace_id"]
    assert_equal outer["contexts"]["trace"]["span_id"], inner["contexts"]["trace"]["parent_span_id"]
  end

  def test_write_envelopes_tightens_an_existing_file
    Dir.mktmpdir do |dir|
      path = File.join(dir, "trace.envelope")
      File.write(path, "old")
      File.chmod(0o644, path)
      SpinProfiler::TelemetryExport.write_envelopes(path, "new")
      assert_equal ["new", 0o600], [File.read(path), File.stat(path).mode & 0o777]
    end
  end

  def test_cli_export_to_0600_file_summary_and_exit_codes
    Dir.mktmpdir("spin profiler export ") do |dir|
      out_path = File.join(dir, "trace.envelope")
      stdout = StringIO.new
      stderr = StringIO.new
      code = SpinProfiler::CLI.run(
        ["export", "--output", out_path, "--summary-json", "--environment", "test", "--release", "r1-日本", DESK_FIXTURE],
        stdout: stdout, stderr: stderr, stdin: StringIO.new
      )
      assert_equal 0, code, stderr.string
      assert_equal 0o600, File.stat(out_path).mode & 0o777
      summary = JSON.parse(stdout.string)
      assert_equal 1, summary["export_version"]
      assert_equal 3, summary["exported_count"]
      assert_equal 1, summary["skipped_standalone"]
      parse_envelopes(File.binread(out_path))

      # Capped output returns exit code 3 unless --allow-incomplete is set.
      cap_path = File.join(dir, "capped.envelope")
      out2 = StringIO.new
      err2 = StringIO.new
      code2 = SpinProfiler::CLI.run(
        ["export", "-o", cap_path, "--max-export-bytes", "900", DESK_FIXTURE],
        stdout: out2, stderr: err2, stdin: StringIO.new
      )
      assert_equal 3, code2
      assert_includes err2.string, "exported"

      out3 = StringIO.new
      err3 = StringIO.new
      code3 = SpinProfiler::CLI.run(
        ["export", "-o", cap_path, "--max-export-bytes", "900", "--allow-incomplete", DESK_FIXTURE],
        stdout: out3, stderr: err3, stdin: StringIO.new
      )
      assert_equal 0, code3

      # Invalid policy and missing file return exit code 2.
      err4 = StringIO.new
      assert_equal 2, SpinProfiler::CLI.run(["export", "--request-ids", "bogus", DESK_FIXTURE], stdout: StringIO.new, stderr: err4, stdin: StringIO.new)
      assert_includes err4.string, "unsupported --request-ids policy"

      err5 = StringIO.new
      assert_equal 2, SpinProfiler::CLI.run(["export", File.join(dir, "missing.jsonl")], stdout: StringIO.new, stderr: err5, stdin: StringIO.new)
      assert_includes err5.string, "export failed"
    end
  end
end
end
