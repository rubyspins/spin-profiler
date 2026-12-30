# frozen_string_literal: true

# Route-level summary aggregated from an offline SpinProfiler::Report.
require "json"

module SpinProfiler
  SUMMARY_VERSION = 1

  # Aggregated latency and query metrics for complete requests on one route.
  class RouteMetrics
    attr_reader :requests, :median_us, :p95_us, :max_queries

    def initialize(requests, median_us, p95_us, max_queries)
      @requests = requests
      @median_us = median_us
      @p95_us = p95_us
      @max_queries = max_queries
    end

    def to_h
      {
        "requests" => @requests,
        "median_us" => @median_us,
        "p95_us" => @p95_us,
        "max_queries" => @max_queries
      }
    end
  end

  # Summary row for one HTTP method and sanitized route pair.
  class RouteEntry
    attr_reader :http_method, :route, :metrics

    def initialize(http_method, route, metrics)
      @http_method = http_method
      @route = route
      @metrics = metrics
    end

    def key = "#{@http_method} #{@route}"
    def requests = @metrics.requests
    def median_us = @metrics.median_us
    def p95_us = @metrics.p95_us
    def max_queries = @metrics.max_queries

    def to_h
      {
        "method" => @http_method,
        "route" => @route,
        "requests" => @metrics.requests,
        "median_us" => @metrics.median_us,
        "p95_us" => @metrics.p95_us,
        "max_queries" => @metrics.max_queries
      }
    end
  end

  # Per-route performance summary computed from a finished SpinProfiler::Report.
  class RouteSummary
    HEADERS = ["METHOD", "ROUTE", "REQUESTS", "MEDIAN", "P95", "MAX QUERIES"].freeze

    attr_reader :routes, :totals

    # Parses an exact uppercase "METHOD ROUTE" specification using the route allowlist.
    def self.parse_route_spec(spec)
      return nil unless spec.is_a?(String) && !spec.match?(/[\r\n]/)

      method, route, extra = spec.strip.split
      return nil unless extra.nil? && valid_method?(method) && valid_route?(route)

      [method, route]
    end

    def self.valid_method?(method) = METHODS.include?(method) || method == "OTHER"

    def self.valid_route?(route) = !route.nil? && !route.empty? && Sanitize.route_ok(route) == route

    def self.from_report(report)
      report.finish!
      grouped, complete_requests, incomplete_requests = group_requests(report.requests)
      entries = build_entries(grouped)
      totals = build_totals(report, entries.length, complete_requests, incomplete_requests)
      new(entries, totals)
    end

    def self.group_requests(requests)
      grouped = {}
      complete = 0
      incomplete = 0
      requests.each do |req|
        if req.incomplete?
          incomplete += 1
        else
          complete += 1
          record_request(grouped, req)
        end
      end
      [grouped, complete, incomplete]
    end

    def self.record_request(grouped, req)
      key = "#{req.method} #{req.route}"
      bucket = (grouped[key] ||= [req.method, req.route, [], 0])
      bucket[2] << req.elapsed_us
      queries = req.app_query_count
      bucket[3] = queries if queries > bucket[3]
    end

    def self.build_entries(grouped)
      entries = []
      grouped.each_value do |bucket|
        latencies = bucket[2].sort
        metrics = RouteMetrics.new(latencies.length, median_us(latencies), p95_us(latencies), bucket[3])
        entries << RouteEntry.new(bucket[0], bucket[1], metrics)
      end
      sort_entries(entries)
    end

    def self.sort_entries(entries)
      entries.sort do |left, right|
        cmp = right.p95_us <=> left.p95_us
        cmp = right.max_queries <=> left.max_queries if cmp == 0
        cmp = left.http_method <=> right.http_method if cmp == 0
        cmp == 0 ? left.route <=> right.route : cmp
      end
    end

    def self.median_us(sorted)
      count = sorted.length
      mid = count / 2
      count.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    end

    def self.p95_us(sorted)
      count = sorted.length
      idx = ((95 * count + 99) / 100) - 1
      idx = 0 if idx < 0
      sorted[idx]
    end

    def self.build_totals(report, route_count, complete_requests, incomplete_requests)
      {
        "routes" => route_count,
        "requests" => report.requests.length,
        "complete_requests" => complete_requests,
        "incomplete_requests" => incomplete_requests,
        "standalone_count" => report.standalone.length,
        "event_count" => report.event_count,
        "incomplete_count" => report.incomplete_count,
        "dropped_total" => report.total_dropped,
        "invalid_records" => report.invalid_records,
        "orphans" => report.orphans,
        "corrupt_lines" => report.corrupt_lines,
        "unsupported_lines" => report.unsupported_lines
      }
    end

    def self.pad_right(text, width)
      gap = width - text.length
      gap > 0 ? text + (" " * gap) : text
    end

    def self.pad_left(text, width)
      gap = width - text.length
      gap > 0 ? (" " * gap) + text : text
    end

    def self.column_widths(headers, rows)
      widths = headers.map(&:length)
      rows.each do |row|
        idx = 0
        while idx < row.length
          len = row[idx].length
          widths[idx] = len if len > widths[idx]
          idx += 1
        end
      end
      widths
    end

    def initialize(routes, totals)
      @routes = routes
      @totals = totals
      @by_key = {}
      routes.each { |entry| @by_key[entry.key] = entry }
    end

    def [](key) = @by_key[key]

    def incomplete_count = @totals["incomplete_count"]
    def dropped_total = @totals["dropped_total"]
    def invalid_records = @totals["invalid_records"]
    def event_count = @totals["event_count"]

    def to_h
      {
        "summary_version" => SUMMARY_VERSION,
        "event_schema" => SCHEMA,
        "totals" => @totals,
        "routes" => @routes.map(&:to_h)
      }
    end

    def to_json(*_args) = JSON.generate(to_h)

    def to_pretty_json = JSON.pretty_generate(to_h)

    def to_text
      lines = []
      append_table(lines) unless @routes.empty?
      lines << footer_line
      append_warning(lines)
      lines.join("\n") + "\n"
    end

    private

    def append_table(lines)
      rows = @routes.map { |entry| format_row(entry) }
      widths = RouteSummary.column_widths(HEADERS, rows)
      lines << format_columns(HEADERS, widths)
      rows.each { |row| lines << format_columns(row, widths) }
    end

    def format_row(entry)
      [
        entry.http_method,
        entry.route,
        entry.requests.to_s,
        "#{entry.median_us}us",
        "#{entry.p95_us}us",
        entry.max_queries.to_s
      ]
    end

    def format_columns(row, widths)
      [
        RouteSummary.pad_right(row[0], widths[0]),
        RouteSummary.pad_right(row[1], widths[1]),
        RouteSummary.pad_left(row[2], widths[2]),
        RouteSummary.pad_left(row[3], widths[3]),
        RouteSummary.pad_left(row[4], widths[4]),
        RouteSummary.pad_left(row[5], widths[5])
      ].join("  ")
    end

    def footer_line
      "[spin-profiler] summary: routes=#{@totals["routes"]} requests=#{@totals["complete_requests"]} " \
      "incomplete=#{@totals["incomplete_count"]} dropped=#{@totals["dropped_total"]}"
    end

    def append_warning(lines)
      incomplete = @totals["incomplete_count"]
      dropped = @totals["dropped_total"]
      return if incomplete == 0 && dropped == 0 && invalid_records == 0

      lines << "[spin-profiler] warning: capture has incomplete=#{incomplete} " \
               "incomplete_requests=#{@totals["incomplete_requests"]} dropped=#{dropped} invalid=#{invalid_records}"
    end
  end
end
