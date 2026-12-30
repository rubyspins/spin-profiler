# frozen_string_literal: true

# Compares two offline RouteSummary reports to highlight query and latency changes.
require "json"
require_relative "summary"
require_relative "explain"

module SpinProfiler
  DIFF_VERSION = 1

  # Comparison row for one HTTP method and sanitized route across two captures.
  class DiffRoute
    STATUS_RANK = {
      "regressed" => 0,
      "improved" => 1,
      "unchanged" => 2,
      "added" => 3,
      "missing" => 4
    }.freeze

    attr_reader :before, :after, :status, :delta

    def self.build(before_entry, after_entry)
      if before_entry && after_entry
        delta = compute_delta(before_entry, after_entry)
        status = classify_change(delta["max_queries"])
        new(before_entry, after_entry, status, delta)
      elsif after_entry
        new(nil, after_entry, "added", nil)
      else
        new(before_entry, nil, "missing", nil)
      end
    end

    def self.compute_delta(before_entry, after_entry)
      {
        "requests" => after_entry.requests - before_entry.requests,
        "median_us" => after_entry.median_us - before_entry.median_us,
        "p95_us" => after_entry.p95_us - before_entry.p95_us,
        "max_queries" => after_entry.max_queries - before_entry.max_queries
      }
    end

    def self.classify_change(query_delta)
      return "regressed" if query_delta > 0
      return "improved" if query_delta < 0

      "unchanged"
    end

    def initialize(before_entry, after_entry, status, delta)
      @before = before_entry
      @after = after_entry
      @status = status
      @delta = delta
    end

    def http_method = (@after || @before).http_method
    def route = (@after || @before).route
    def regressed? = @status == "regressed"
    def sort_rank = STATUS_RANK[@status] || 5
    def query_delta = @delta ? @delta["max_queries"] : 0
    def sort_latency_us = @after ? @after.p95_us : @before.p95_us

    def to_h
      {
        "method" => http_method,
        "route" => route,
        "status" => @status,
        "before" => @before ? @before.metrics.to_h : nil,
        "after" => @after ? @after.metrics.to_h : nil,
        "delta" => @delta
      }
    end
  end

  # Text table formatter for CaptureDiff output.
  module DiffFormatter
    HEADERS = ["STATUS", "METHOD", "ROUTE", "REQUESTS", "MEDIAN", "P95", "MAX QUERIES"].freeze

    def self.render(diff, outcome)
      lines = []
      append_table(lines, diff.routes) unless diff.routes.empty?
      append_explanations(lines, diff) if diff.explanations?
      append_gate_failures(lines, diff, outcome) if outcome[:status] == "fail"
      counts = diff.summary_counts
      lines << footer_line(counts, outcome)
      if diff.no_shared_routes?(counts)
        lines << "[spin-profiler] warning: no shared routes. Query regressions could not be checked. Compare the same HTTP methods and routes."
      end
      append_warning(lines, diff, counts)
      lines.join("\n") + "\n"
    end

    def self.append_table(lines, routes)
      rows = routes.map { |entry| format_row(entry) }
      widths = RouteSummary.column_widths(HEADERS, rows)
      lines << format_columns(HEADERS, widths)
      rows.each { |row| lines << format_columns(row, widths) }
    end

    def self.format_row(entry)
      before = entry.before
      after = entry.after
      [
        entry.status,
        entry.http_method,
        entry.route,
        "#{before ? before.requests : 0} -> #{after ? after.requests : 0}",
        format_us_pair(before&.median_us, after&.median_us),
        format_us_pair(before&.p95_us, after&.p95_us),
        format_queries_pair(before, after, entry.delta)
      ]
    end

    def self.format_us_pair(before_us, after_us)
      left = before_us.nil? ? "-" : "#{before_us}us"
      right = after_us.nil? ? "-" : "#{after_us}us"
      "#{left} -> #{right}"
    end

    def self.format_queries_pair(before, after, delta)
      return "- -> #{after.max_queries}" if before.nil?
      return "#{before.max_queries} -> -" if after.nil?

      change = delta["max_queries"]
      signed = change > 0 ? "+#{change}" : change.to_s
      "#{before.max_queries} -> #{after.max_queries} (#{signed})"
    end

    def self.format_columns(row, widths)
      [
        RouteSummary.pad_right(row[0], widths[0]),
        RouteSummary.pad_right(row[1], widths[1]),
        RouteSummary.pad_right(row[2], widths[2]),
        RouteSummary.pad_left(row[3], widths[3]),
        RouteSummary.pad_left(row[4], widths[4]),
        RouteSummary.pad_left(row[5], widths[5]),
        RouteSummary.pad_left(row[6], widths[6])
      ].join("  ")
    end

    def self.append_explanations(lines, diff)
      lines << "Explanations (first peak request per side; examples only; different inputs or moved lines can change attribution):"
      any_unavailable = false
      diff.regressions.each do |entry|
        expl = diff.explanation_for(entry)
        next unless expl

        any_unavailable ||= expl.unavailable?
        append_route_explanation(lines, entry, expl)
      end
      return unless any_unavailable

      lines << "Hint: some queries have source=unavailable. On CRuby, pass capture_source: true and app_root to Collector.new; " \
               "on CRuby and Spinel, wrap call sites with SpinProfiler.with_source(\"app/file.rb:12\"). Explicit host sources take precedence."
    end

    def self.append_route_explanation(lines, entry, expl)
      before = expl.before
      after = expl.after
      lines << "#{entry.http_method} #{entry.route}  " \
               "max queries #{before["max_queries"]} -> #{after["max_queries"]} (#{signed_delta(expl.delta)})  " \
               "requests #{before["requests"]} -> #{after["requests"]}  " \
               "peak ties #{before["peak_ties"]} -> #{after["peak_ties"]}"
      append_explanation_changes(lines, expl)
    end

    def self.append_explanation_changes(lines, expl)
      rows = expl.changes.map { |item| format_explanation_row(item) }
      widths = explanation_widths(rows, expl)
      rows.each { |row| lines << format_explanation_columns(row, widths) }
      return unless expl.omitted_groups > 0

      label = expl.omitted_groups == 1 ? "group" : "groups"
      rem = RouteSummary.pad_left(signed_delta(expl.omitted_delta), widths[0])
      lines << "  #{rem}  (#{expl.omitted_groups} more changed #{label} omitted)"
    end

    def self.format_explanation_row(item) = [signed_delta(item["delta"]), item["operation"], item["source"], "#{item["before"]} -> #{item["after"]}"]

    def self.format_explanation_columns(row, widths)
      "  #{RouteSummary.pad_left(row[0], widths[0])}  " \
        "#{RouteSummary.pad_right(row[1], widths[1])}  " \
        "#{RouteSummary.pad_right(row[2], widths[2])}  #{row[3]}"
    end

    def self.explanation_widths(rows, expl)
      widths = RouteSummary.column_widths(["", "", "", ""], rows)
      if expl.omitted_groups > 0
        rem_len = signed_delta(expl.omitted_delta).length
        widths[0] = rem_len if rem_len > widths[0]
      end
      widths
    end

    def self.signed_delta(value) = value > 0 ? "+#{value}" : value.to_s

    def self.append_gate_failures(lines, diff, outcome)
      append_failures(lines, diff.regressions) if outcome[:fail_on_query_increase]
      append_coverage_failures(lines, outcome[:coverage_failures])
    end

    def self.append_failures(lines, regressions)
      regressions.each do |entry|
        lines << "[spin-profiler] FAIL query_increase #{entry.http_method} #{entry.route} " \
                 "before=#{entry.before.max_queries} after=#{entry.after.max_queries} (+#{entry.query_delta})"
      end
    end

    def self.append_coverage_failures(lines, failures)
      return if failures.nil? || failures.empty?

      failures.each do |failure|
        lines << "[spin-profiler] FAIL missing_route #{failure["method"]} #{failure["route"]} " \
                 "before=#{failure["before_requests"]} after=#{failure["after_requests"]} missing=#{failure["missing_in"]}"
      end
    end

    def self.footer_line(counts, outcome)
      line = "[spin-profiler] diff: status=#{outcome[:status]} compared=#{counts["compared"]} " \
             "regressed=#{counts["regressed"]} improved=#{counts["improved"]} " \
             "unchanged=#{counts["unchanged"]} added=#{counts["added"]} missing=#{counts["missing"]} " \
             "incomplete=#{counts["incomplete_before"]}/#{counts["incomplete_after"]} " \
             "dropped=#{counts["dropped_before"]}/#{counts["dropped_after"]}"
      required = outcome[:required_routes]
      if required && !required.empty?
        missing_count = (outcome[:coverage_failures] || []).length
        line += " required=#{required.length} missing_required=#{missing_count}"
      end
      line
    end

    def self.append_warning(lines, diff, counts)
      return unless diff.incomplete?

      lines << "[spin-profiler] warning: incomplete comparison " \
               "(before: incomplete=#{counts["incomplete_before"]} dropped=#{counts["dropped_before"]}; " \
               "after: incomplete=#{counts["incomplete_after"]} dropped=#{counts["dropped_after"]})"
      return if diff.before.invalid_records == 0 && diff.after.invalid_records == 0

      lines << "[spin-profiler] warning: invalid records before=#{diff.before.invalid_records} after=#{diff.after.invalid_records}"
    end
  end

  # Before-and-after performance comparison built from two RouteSummary objects.
  class CaptureDiff
    attr_reader :before, :after, :routes

    def self.from_reports(before_report, after_report) = compare(RouteSummary.from_report(before_report), RouteSummary.from_report(after_report))

    def self.explain_reports(before_report, after_report, max_groups: EXPLAIN_MAX_GROUPS)
      before_summary = RouteSummary.from_report(before_report)
      after_summary = RouteSummary.from_report(after_report)
      rows = build_rows(before_summary, after_summary)
      explanations = RouteExplanation.for_routes(before_report, after_report, rows, max_groups:)
      new(before_summary, after_summary, rows, explanations)
    end

    def self.compare(before_summary, after_summary) = new(before_summary, after_summary, build_rows(before_summary, after_summary))

    def self.build_rows(before_summary, after_summary)
      keys = collect_keys(before_summary, after_summary)
      sort_rows(keys.map { |key| DiffRoute.build(before_summary[key], after_summary[key]) })
    end

    def self.collect_keys(before_summary, after_summary)
      seen = {}
      keys = []
      [before_summary, after_summary].each do |summary|
        summary.routes.each do |entry|
          key = entry.key
          next if seen[key]

          seen[key] = true
          keys << key
        end
      end
      keys
    end

    def self.sort_rows(rows)
      rows.sort do |left, right|
        cmp = left.sort_rank <=> right.sort_rank
        cmp = right.query_delta <=> left.query_delta if cmp == 0
        cmp = right.sort_latency_us <=> left.sort_latency_us if cmp == 0
        cmp = left.http_method <=> right.http_method if cmp == 0
        cmp == 0 ? left.route <=> right.route : cmp
      end
    end

    def initialize(before_summary, after_summary, routes, explanations = {})
      @before = before_summary
      @after = after_summary
      @routes = routes
      @explanations = explanations
    end

    def explanations? = !@explanations.empty?

    def explanation_for(entry) = @explanations["#{entry.http_method} #{entry.route}"]

    def regressions = @routes.select(&:regressed?)

    def missing? = @before.event_count == 0 || @after.event_count == 0

    def incomplete?
      @before.incomplete_count > 0 || @after.incomplete_count > 0 ||
        @before.dropped_total > 0 || @after.dropped_total > 0 ||
        @before.invalid_records > 0 || @after.invalid_records > 0
    end

    def missing_required_routes(required_routes)
      return [] if required_routes.nil? || required_routes.empty?

      failures = []
      required_routes.each do |pair|
        method = pair[0]
        route = pair[1]
        key = "#{method} #{route}"
        before_count = @before[key] ? @before[key].requests : 0
        after_count = @after[key] ? @after[key].requests : 0
        next if before_count > 0 && after_count > 0

        failures << {
          "method" => method,
          "route" => route,
          "before_requests" => before_count,
          "after_requests" => after_count,
          "missing_in" => missing_side(before_count, after_count)
        }
      end
      failures
    end

    def evaluate(fail_mode = :advisory, incomplete_mode = :strict, required_routes: nil)
      req_list = required_routes.nil? ? [] : required_routes
      coverage_failures = missing_required_routes(req_list)
      fail_on_queries = fail_mode == :fail_on_query_increase
      status, exit_code = resolve_status(fail_on_queries, incomplete_mode, coverage_failures)
      {
        status:,
        exit_code:,
        fail_on_query_increase: fail_on_queries,
        required_routes: req_list,
        coverage_failures:
      }
    end

    def summary_counts
      counts = { "regressed" => 0, "improved" => 0, "unchanged" => 0, "added" => 0, "missing" => 0 }
      @routes.each { |entry| counts[entry.status] += 1 }
      counts["compared"] = counts["regressed"] + counts["improved"] + counts["unchanged"]
      counts["incomplete_before"] = @before.incomplete_count
      counts["incomplete_after"] = @after.incomplete_count
      counts["dropped_before"] = @before.dropped_total
      counts["dropped_after"] = @after.dropped_total
      counts
    end

    def no_shared_routes?(counts) = !missing? && counts["compared"] == 0

    def payload_for(outcome)
      counts = summary_counts
      payload = {
        "diff_version" => DIFF_VERSION,
        "event_schema" => SCHEMA,
        "status" => outcome[:status],
        "exit_code" => outcome[:exit_code],
        "fail_on_query_increase" => outcome[:fail_on_query_increase],
        "before" => @before.totals,
        "after" => @after.totals,
        "summary" => counts,
        "warnings" => no_shared_routes?(counts) ? ["no_shared_routes"] : [],
        "regressions" => regressions.map { |entry| route_payload(entry) },
        "routes" => @routes.map { |entry| route_payload(entry) }
      }
      required = outcome[:required_routes]
      if required && !required.empty?
        payload["required_routes"] = required.map { |pair| "#{pair[0]} #{pair[1]}" }
        payload["coverage_failures"] = outcome[:coverage_failures] || []
      end
      payload
    end

    def to_text(outcome) = DiffFormatter.render(self, outcome)

    private

    def route_payload(entry)
      hash = entry.to_h
      expl = explanation_for(entry)
      hash["explanation"] = expl.to_h if expl
      hash
    end

    def missing_side(before_count, after_count)
      return "both" if before_count == 0 && after_count == 0
      return "before" if before_count == 0

      "after"
    end

    def resolve_status(fail_on_queries, incomplete_mode, coverage_failures)
      return ["missing", 2] if missing?
      return ["truncated", 3] if incomplete? && incomplete_mode != :allow_incomplete
      return ["fail", 1] if (fail_on_queries && !regressions.empty?) || !coverage_failures.empty?

      ["pass", 0]
    end
  end
end
