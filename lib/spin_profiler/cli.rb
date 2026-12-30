# frozen_string_literal: true

# The spin-profiler command. It runs on CRuby, and bin/check-cli keeps it compiling with Spinel.
require "optparse"
require_relative "report"
require_relative "diff"

module SpinProfiler
  class CLI
    USAGE = <<~TEXT
      Usage: spin-profiler <command> [options] [path]

      Commands:
        report [--format text|json] [--pretty] [--max-bytes N] [PATH]
                                   Report requests from a saved local JSONL capture (or stdin).
        summary [--format text|json] [--pretty] [--max-bytes N] [PATH]
                                   Summarize complete requests by HTTP method and route.
        check [options] [PATH]     Check capture against query count budgets and N+1 diagnostics.
                                   Exit codes: 0 pass, 1 budget/N+1 failure, 2 usage/missing, 3 truncated.
        diff [options] BEFORE AFTER
                                   Compare two captures by method and route (--explain, --require-route).
                                   Exit codes: 0 pass, 1 query increase/missing route, 2 usage/missing, 3 truncated.
        export [options] [PATH]    Export redacted transaction envelopes offline to a local file or stdout.
                                   Exit codes: 0 ok, 2 usage/missing/write error, 3 incomplete/truncated.
        build [options] FILE       Measure a native Spinel build and check optional size/time budgets.
        version                    Print gem version.
        help                       Show this help.
    TEXT

    def self.run(argv, stdout: $stdout, stderr: $stderr, stdin: $stdin) = new(stdout:, stderr:, stdin:).run(argv.dup)

    def self.parse_route_max_queries(specs)
      budgets = {}
      specs.each do |spec|
        parsed = parse_route_budget(spec)
        return [nil, "invalid --route-max-queries (expected 'METHOD ROUTE=N' with N >= 0)"] unless parsed

        budgets[parsed[0]] = parsed[1]
      end
      [budgets, nil]
    end

    def self.parse_required_routes(specs)
      seen = {}
      routes = []
      specs.each do |spec|
        parsed = RouteSummary.parse_route_spec(spec)
        return [nil, "invalid --require-route (expected 'METHOD ROUTE')"] unless parsed && parsed[1] != "(other)"

        key = "#{parsed[0]} #{parsed[1]}"
        next if seen[key]

        seen[key] = true
        routes << parsed
      end
      [routes, nil]
    end

    def self.parse_route_budget(spec)
      return nil unless spec.is_a?(String)

      eq_idx = spec.rindex("=")
      return nil if eq_idx.nil?

      lhs = spec[0, eq_idx]
      rhs = spec[(eq_idx + 1)..]
      return nil unless rhs && /\A\d+\z/.match?(rhs)

      parsed = RouteSummary.parse_route_spec(lhs)
      return nil unless parsed

      ["#{parsed[0]} #{parsed[1]}", rhs.to_i]
    end

    def initialize(stdout: $stdout, stderr: $stderr, stdin: $stdin)
      @stdout = stdout
      @stderr = stderr
      @stdin = stdin
    end

    def run(argv)
      cmd = argv.shift
      case cmd
      when nil, "help", "-h", "--help"
        @stdout.print USAGE
        0
      when "version", "-v", "--version"
        @stdout.puts "spin-profiler #{SpinProfiler::VERSION}"
        0
      when "build"
        require_relative "build_profile"
        BuildProfile.run(argv, @stdout, @stderr)
      when "report"
        run_report(argv)
      when "summary"
        run_summary(argv)
      when "check"
        run_check(argv)
      when "diff"
        run_diff(argv)
      when "export"
        run_export(argv)
      else
        @stderr.puts "spin-profiler: unknown command '#{cmd}'"
        @stderr.print USAGE
        2
      end
    end

    private

    def run_report(argv)
      format = "text"
      pretty = false
      max_bytes = nil

      parser = OptionParser.new do |o|
        o.banner = "Usage: spin-profiler report [--format text|json] [--pretty] [--max-bytes N] [PATH]"
        o.on("-f", "--format FORMAT", "Output format: text or json (default: text)") { |v| format = v }
        o.on("--pretty", "Pretty-print JSON output") { pretty = true }
        o.on("--max-bytes N", Integer, "Maximum capture bytes to read") { |v| max_bytes = v }
        o.on("-h", "--help", "Show help") do
          @stdout.puts o
          return 0
        end
      end

      begin
        parser.parse!(argv)
      rescue OptionParser::ParseError => e
        @stderr.puts "spin-profiler: #{e.message}"
        return 2
      end

      unless format == "text" || format == "json"
        @stderr.puts "spin-profiler: unsupported format '#{format}' (expected text or json)"
        return 2
      end

      if max_bytes && max_bytes <= 0
        @stderr.puts "spin-profiler: --max-bytes must be positive"
        return 2
      end

      if argv.length > 1
        @stderr.puts "spin-profiler: expected at most one capture file path"
        return 2
      end

      path = argv[0]
      report = if path.nil? || path == "-"
                 if path.nil? && @stdin.respond_to?(:tty?) && @stdin.tty?
                   @stderr.puts "spin-profiler: pass a capture file path or pipe JSONL on stdin"
                   return 2
                 end
                 Report.from_io(@stdin, max_bytes:)
               else
                 Report.from_file(path, max_bytes:)
               end

      if format == "json"
        @stdout.puts report.to_json(pretty:)
      else
        @stdout.print report.to_text
      end
      0
    rescue SystemCallError, IOError => e
      @stderr.puts "spin-profiler: cannot read capture: #{e.message}"
      2
    end

    def run_summary(argv)
      format = "text"
      pretty = false
      max_bytes = nil

      parser = OptionParser.new do |o|
        o.banner = "Usage: spin-profiler summary [--format text|json] [--pretty] [--max-bytes N] [PATH]"
        o.on("-f", "--format FORMAT", "Output format: text or json (default: text)") { |v| format = v }
        o.on("--pretty", "Pretty-print JSON output") { pretty = true }
        o.on("--max-bytes N", Integer, "Maximum capture bytes to read") { |v| max_bytes = v }
        o.on("-h", "--help", "Show help") do
          @stdout.puts o
          return 0
        end
      end

      begin
        parser.parse!(argv)
      rescue OptionParser::ParseError => e
        @stderr.puts "spin-profiler: #{e.message}"
        return 2
      end

      unless format == "text" || format == "json"
        @stderr.puts "spin-profiler: unsupported format '#{format}' (expected text or json)"
        return 2
      end

      if max_bytes && max_bytes <= 0
        @stderr.puts "spin-profiler: --max-bytes must be positive"
        return 2
      end

      if argv.length > 1
        @stderr.puts "spin-profiler: expected at most one capture file path"
        return 2
      end

      report = read_capture(argv[0], max_bytes)
      return 2 unless report

      summary = report.route_summary
      if format == "json"
        @stdout.puts(pretty ? summary.to_pretty_json : summary.to_json)
      else
        @stdout.print summary.to_text
      end
      0
    rescue SystemCallError, IOError => e
      @stderr.puts "spin-profiler: cannot read capture: #{e.message}"
      2
    end

    def read_capture(path, max_bytes)
      if path.nil? || path == "-"
        if path.nil? && @stdin.tty?
          @stderr.puts "spin-profiler: pass a capture file path or pipe JSONL on stdin"
          return nil
        end
        Report.from_io(@stdin, max_bytes:)
      else
        Report.from_file(path, max_bytes:)
      end
    end

    def run_check(argv)
      format = "text"
      pretty = false
      max_bytes = nil
      max_queries = nil
      route_budget_specs = []
      n_plus_one = DEFAULT_N_PLUS_ONE_THRESHOLD
      repeated_write = DEFAULT_REPEATED_WRITE_THRESHOLD
      slow_query_us = DEFAULT_SLOW_QUERY_US
      min_samples = DEFAULT_MIN_SAMPLES
      suppress = []
      fail_on_slow = false
      fail_on_repeated_write = false
      allow_incomplete = false

      parser = OptionParser.new do |o|
        o.banner = "Usage: spin-profiler check [options] [PATH]"
        o.on("-f", "--format FORMAT", "Output format: text or json (default: text)") { |v| format = v }
        o.on("--pretty", "Pretty-print JSON output") { pretty = true }
        o.on("--max-bytes N", Integer, "Maximum capture bytes to read") { |v| max_bytes = v }
        o.on("--max-queries N", Integer, "Max non-transaction queries per request (deterministic CI budget)") { |v| max_queries = v }
        o.on("--route-max-queries SPEC", "Per-route query limit 'METHOD ROUTE=N' (repeatable)") do |v|
          route_budget_specs << v
        end
        o.on("--n-plus-one N", Integer, "Repeated read threshold per request (default: 3, 0 disables)") { |v| n_plus_one = v }
        o.on("--repeated-write N", Integer, "Repeated write threshold per request (default: 3, 0 disables)") { |v| repeated_write = v }
        o.on("--slow-query-us US", Integer, "Slow query advisory threshold in microseconds (default: 50000, 0 disables)") { |v| slow_query_us = v }
        o.on("--slow-query-ms MS", Integer, "Slow query advisory threshold in milliseconds") { |v| slow_query_us = v * 1000 }
        o.on("--min-samples N", Integer, "Minimum matching requests before warning (default: 1)") { |v| min_samples = v }
        o.on("--suppress RULE", "Suppress diagnostic (statement:N, route:R, source:S, kind:K, operation:O)") { |v| suppress << v }
        o.on("--fail-on-slow", "Treat slow_query timing warnings as exit-1 failures (advisory by default)") { fail_on_slow = true }
        o.on("--fail-on-repeated-write", "Treat repeated_write warnings as exit-1 failures (advisory by default)") { fail_on_repeated_write = true }
        o.on("--allow-incomplete", "Do not exit 3 on incomplete or truncated captures") { allow_incomplete = true }
        o.on("-h", "--help", "Show help") do
          @stdout.puts o
          return 0
        end
      end

      begin
        parser.parse!(argv)
      rescue OptionParser::ParseError => e
        @stderr.puts "spin-profiler: #{e.message}"
        return 2
      end

      unless format == "text" || format == "json"
        @stderr.puts "spin-profiler: unsupported format '#{format}' (expected text or json)"
        return 2
      end

      if max_bytes && max_bytes <= 0
        @stderr.puts "spin-profiler: --max-bytes must be positive"
        return 2
      end

      if max_queries && max_queries < 0
        @stderr.puts "spin-profiler: --max-queries must be non-negative"
        return 2
      end

      route_max_queries, budget_error = CLI.parse_route_max_queries(route_budget_specs)
      if budget_error
        @stderr.puts "spin-profiler: #{budget_error}"
        return 2
      end

      if n_plus_one < 0 || repeated_write < 0 || slow_query_us < 0 || min_samples < 1
        @stderr.puts "spin-profiler: thresholds must be non-negative and --min-samples >= 1"
        return 2
      end

      if argv.length > 1
        @stderr.puts "spin-profiler: expected at most one capture file path"
        return 2
      end

      path = argv[0]
      report = if path.nil? || path == "-"
                 if path.nil? && @stdin.respond_to?(:tty?) && @stdin.tty?
                   @stderr.puts "spin-profiler: pass a capture file path or pipe JSONL on stdin"
                   return 2
                 end
                 Report.from_io(@stdin, max_bytes:)
               else
                 Report.from_file(path, max_bytes:)
               end

      diag = report.diagnostics(
        n_plus_one_threshold: n_plus_one,
        repeated_write_threshold: repeated_write,
        slow_query_us:,
        min_samples:,
        suppress:
      )

      failures = []
      advisory = []

      if max_queries || !route_max_queries.empty?
        report.requests.each do |req|
          key = "#{req.method} #{req.route}"
          limit = route_max_queries.key?(key) ? route_max_queries[key] : max_queries
          next if limit.nil?

          actual = req.app_query_count
          next unless actual > limit

          failures << {
            "kind" => "query_budget",
            "route" => req.route,
            "method" => req.method,
            "request_span" => req.span,
            "actual" => actual,
            "max" => limit,
            "advice" => "Reduce query count to at most #{limit} for #{req.method} #{req.route}."
          }
        end
      end

      diag.diagnostics.each do |d|
        h = d.to_h
        is_failure = case d.kind
                     when "possible_n_plus_one" then true
                     when "slow_query" then fail_on_slow
                     when "repeated_write" then fail_on_repeated_write
                     else false
                     end
        if is_failure
          failures << h
        else
          advisory << h
        end
      end

      truncated = report.incomplete_count > 0 || report.total_dropped > 0 || report.invalid_records > 0 ||
                  diag.dropped_groups > 0 || diag.dropped_warnings > 0

      if report.event_count == 0
        status = "missing"
        exit_code = 2
      elsif truncated && !allow_incomplete
        status = "truncated"
        exit_code = 3
      elsif !failures.empty?
        status = "fail"
        exit_code = 1
      else
        status = "pass"
        exit_code = 0
      end

      payload = {
        "check_version" => CHECK_VERSION,
        "event_schema" => SCHEMA,
        "status" => status,
        "exit_code" => exit_code,
        "thresholds" => {
          "max_queries" => max_queries,
          "route_max_queries" => route_max_queries,
          "n_plus_one" => n_plus_one,
          "repeated_write" => repeated_write,
          "slow_query_us" => slow_query_us,
          "min_samples" => min_samples,
          "fail_on_slow" => fail_on_slow,
          "fail_on_repeated_write" => fail_on_repeated_write
        },
        "summary" => {
          "request_count" => report.requests.length,
          "event_count" => report.event_count,
          "incomplete_count" => report.incomplete_count,
          "dropped_total" => report.total_dropped,
          "corrupt_lines" => report.corrupt_lines,
          "unsupported_lines" => report.unsupported_lines,
          "orphans" => report.orphans,
          "dropped_groups" => diag.dropped_groups,
          "dropped_warnings" => diag.dropped_warnings,
          "suppressed" => diag.suppressed_count,
          "transaction_controls" => diag.transaction_control_count,
          "failure_count" => failures.length,
          "advisory_count" => advisory.length
        },
        "failures" => failures,
        "advisory" => advisory
      }

      if format == "json"
        @stdout.puts(pretty ? JSON.pretty_generate(payload) : JSON.generate(payload))
      else
        failures.each do |f|
          if f["kind"] == "query_budget"
            @stdout.puts "[spin-profiler] FAIL query_budget #{f["method"]} #{f["route"]} actual=#{f["actual"]} max=#{f["max"]} | #{f["advice"]}"
          else
            @stdout.puts "[spin-profiler] FAIL #{format_diag_hash(f)}"
          end
        end
        advisory.each do |a|
          @stdout.puts "[spin-profiler] WARN #{format_diag_hash(a)}"
        end
        @stdout.puts "[spin-profiler] warning: invalid records=#{report.invalid_records}" if report.invalid_records > 0
        @stdout.puts "[spin-profiler] check: status=#{status} requests=#{report.requests.length} " \
                     "failures=#{failures.length} advisory=#{advisory.length} " \
                     "incomplete=#{report.incomplete_count} dropped=#{report.total_dropped}"
      end
      exit_code
    rescue SystemCallError, IOError => e
      @stderr.puts "spin-profiler: cannot read capture: #{e.message}"
      2
    end

    def format_diag_hash(h)
      stmt = h["statement"] ? "##{h["statement"]}" : "unknown"
      fail_part = h["failed_count"] > 0 ? " failed=#{h["failed_count"]}" : ""
      thresh_unit = h["kind"] == "slow_query" ? "#{h["threshold"]}us" : h["threshold"].to_s
      "#{h["kind"]} #{h["method"]} #{h["route"]} stmt=#{stmt} op=#{h["operation"]} " \
      "source=#{h["source"]} count=#{h["count"]}#{fail_part} total=#{h["total_us"]}us " \
      "max=#{h["max_us"]}us threshold=#{thresh_unit} | #{h["advice"]}"
    end

    def run_diff(argv)
      opts = parse_diff_options(argv)
      return opts if opts.is_a?(Integer)

      return 2 unless valid_diff_args?(argv, opts)

      before_report = read_capture(argv[0], opts[:max_bytes])
      after_report = read_capture(argv[1], opts[:max_bytes])
      return 2 unless before_report && after_report

      diff = if opts[:explain]
               CaptureDiff.explain_reports(before_report, after_report, max_groups: opts[:max_explain_groups])
             else
               CaptureDiff.from_reports(before_report, after_report)
             end
      emit_diff(diff, opts)
    rescue SystemCallError, IOError => e
      @stderr.puts "spin-profiler: cannot read capture: #{e.message}"
      2
    end

    def parse_diff_options(argv)
      opts = {
        format: "text",
        pretty: false,
        max_bytes: nil,
        fail_mode: :advisory,
        incomplete_mode: :strict,
        explain: false,
        max_explain_groups: EXPLAIN_MAX_GROUPS,
        required_route_specs: [],
        required_routes: []
      }
      parser = OptionParser.new do |o|
        o.banner = "Usage: spin-profiler diff [options] BEFORE AFTER"
        o.on("-f", "--format FORMAT", "Output format: text or json (default: text)") { |v| opts[:format] = v }
        o.on("--pretty", "Pretty-print JSON output") { opts[:pretty] = true }
        o.on("--max-bytes N", Integer, "Maximum capture bytes to read per file") { |v| opts[:max_bytes] = v }
        o.on("--explain", "Explain query increases on shared routes from peak requests") { opts[:explain] = true }
        o.on("--max-explain-groups N", Integer, "Maximum changed groups per route with --explain (default: #{EXPLAIN_MAX_GROUPS})") do |v|
          opts[:max_explain_groups] = v
        end
        o.on("--fail-on-query-increase", "Exit 1 if max queries per request increases on a shared route") do
          opts[:fail_mode] = :fail_on_query_increase
        end
        o.on("--require-route SPEC", "Require at least one complete request for 'METHOD ROUTE' in both captures (repeatable)") do |v|
          opts[:required_route_specs] << v
        end
        o.on("--allow-incomplete", "Do not exit 3 on incomplete or truncated captures") do
          opts[:incomplete_mode] = :allow_incomplete
        end
        o.on("-h", "--help", "Show help") do
          @stdout.puts o
          return 0
        end
      end
      parser.parse!(argv)
      opts
    rescue OptionParser::ParseError => e
      @stderr.puts "spin-profiler: #{e.message}"
      2
    end

    def valid_diff_args?(argv, opts)
      error = diff_option_error(opts) || diff_path_error(argv)
      if error
        @stderr.puts "spin-profiler: #{error}"
        return false
      end

      routes, route_error = CLI.parse_required_routes(opts[:required_route_specs])
      if route_error
        @stderr.puts "spin-profiler: #{route_error}"
        return false
      end
      opts[:required_routes] = routes
      true
    end

    def diff_option_error(opts)
      return "unsupported format '#{opts[:format]}' (expected text or json)" unless %w[text json].include?(opts[:format])
      return "--max-bytes must be positive" if opts[:max_bytes] && opts[:max_bytes] <= 0
      return "--max-explain-groups must be positive" if opts[:max_explain_groups] <= 0

      nil
    end

    def diff_path_error(argv)
      return "expected BEFORE and AFTER capture paths" unless argv.length == 2
      return "cannot read both BEFORE and AFTER from stdin" if argv[0] == "-" && argv[1] == "-"

      nil
    end

    def emit_diff(diff, opts)
      outcome = diff.evaluate(opts[:fail_mode], opts[:incomplete_mode], required_routes: opts[:required_routes])
      if opts[:format] == "json"
        payload = diff.payload_for(outcome)
        @stdout.puts(opts[:pretty] ? JSON.pretty_generate(payload) : JSON.generate(payload))
      else
        @stdout.print diff.to_text(outcome)
      end
      outcome[:exit_code]
    end

    def run_export(argv)
      require_relative "telemetry_export"

      output_path = nil
      environment = TelemetryExport::DEFAULT_ENVIRONMENT
      release = ""
      dsn = nil
      request_id_policy = :omit
      max_bytes = nil
      max_export_bytes = DEFAULT_MAX_EXPORT_BYTES
      max_requests = TelemetryExport::DEFAULT_MAX_REQUESTS
      max_spans_per_request = TelemetryExport::DEFAULT_MAX_SPANS_PER_REQUEST
      allow_incomplete = false
      summary_json = false

      parser = OptionParser.new do |o|
        o.banner = "Usage: spin-profiler export [options] [PATH]"
        o.on("-o", "--output PATH", "Write transaction envelopes to local file (0600 permissions)") { |v| output_path = v }
        o.on("--environment ENV", "Deployment environment label (default: development)") { |v| environment = v }
        o.on("--release REL", "Optional release label") { |v| release = v }
        o.on("--dsn DSN", "Optional public DSN for envelope header (secret stripped; never read from ENV)") { |v| dsn = v }
        o.on("--request-ids POLICY", "Request ID policy: omit (default), allow, or trace_id") { |v| request_id_policy = v.to_sym }
        o.on("--max-bytes N", Integer, "Maximum input capture bytes to read") { |v| max_bytes = v }
        o.on("--max-export-bytes N", Integer, "Maximum exported envelope bytes (default: #{DEFAULT_MAX_EXPORT_BYTES})") { |v| max_export_bytes = v }
        o.on("--max-requests N", Integer, "Maximum requests retained during export") { |v| max_requests = v }
        o.on("--max-spans-per-request N", Integer, "Maximum child spans per request") { |v| max_spans_per_request = v }
        o.on("--allow-incomplete", "Do not exit 3 on incomplete or truncated captures/output") { allow_incomplete = true }
        o.on("--summary-json", "Print export summary JSON to stdout (requires --output PATH)") { summary_json = true }
        o.on("-h", "--help", "Show help") do
          @stdout.puts o
          return 0
        end
      end

      begin
        parser.parse!(argv)
      rescue OptionParser::ParseError => e
        @stderr.puts "spin-profiler: #{e.message}"
        return 2
      end

      unless TelemetryExport::REQUEST_ID_POLICIES.include?(request_id_policy)
        @stderr.puts "spin-profiler: unsupported --request-ids policy '#{request_id_policy}' (expected omit, allow, or trace_id)"
        return 2
      end

      if max_bytes && max_bytes <= 0
        @stderr.puts "spin-profiler: --max-bytes must be positive"
        return 2
      end

      if max_export_bytes <= 0
        @stderr.puts "spin-profiler: --max-export-bytes must be positive"
        return 2
      end

      if max_requests < 0 || max_spans_per_request < 0
        @stderr.puts "spin-profiler: --max-requests and --max-spans-per-request must be non-negative"
        return 2
      end

      if summary_json && (output_path.nil? || output_path.empty?)
        @stderr.puts "spin-profiler: --summary-json requires --output PATH"
        return 2
      end

      if argv.length > 1
        @stderr.puts "spin-profiler: expected at most one capture file path"
        return 2
      end

      opts = {
        environment:,
        release:,
        dsn:,
        request_id_policy:,
        max_bytes:,
        max_export_bytes:,
        max_requests:,
        max_spans_per_request:
      }

      path = argv[0]
      result = if path.nil? || path == "-"
                 if path.nil? && @stdin.respond_to?(:tty?) && @stdin.tty?
                   @stderr.puts "spin-profiler: pass a capture file path or pipe JSONL on stdin"
                   return 2
                 end
                 TelemetryExport.from_io(@stdin, **opts)
               else
                 TelemetryExport.from_file(path, **opts)
               end

      if output_path && !output_path.empty?
        TelemetryExport.write_envelopes(output_path, result.payload)
        if summary_json
          @stdout.puts JSON.generate(result.to_h)
        else
          @stderr.puts "[spin-profiler] exported #{result.exported_count}/#{result.request_count} transactions " \
                       "(#{result.bytes} bytes, incomplete=#{result.incomplete_count}, " \
                       "skipped_standalone=#{result.skipped_standalone}, dropped=#{result.total_dropped})"
        end
      else
        @stdout.write(result.payload)
      end

      truncated = result.truncated? || result.incomplete_count > 0
      truncated && !allow_incomplete ? 3 : 0
    rescue ArgumentError => e
      @stderr.puts "spin-profiler: #{e.message}"
      2
    rescue SystemCallError, IOError => e
      @stderr.puts "spin-profiler: export failed: #{e.message}"
      2
    end
  end
end
