# frozen_string_literal: true

# On-demand peak-request query attribution for regressed routes in CaptureDiff.
require_relative "../spin_profiler"

module SpinProfiler
  EXPLAIN_MAX_GROUPS = 10

  # Tracks the first complete request attaining the maximum app query count for one route.
  class PeakSample
    attr_reader :request, :max_queries, :requests, :peak_ties

    def initialize
      @request = nil
      @max_queries = -1
      @requests = 0
      @peak_ties = 0
    end

    def observe(req)
      @requests += 1
      count = req.app_query_count
      if @request.nil? || count > @max_queries
        @request = req
        @max_queries = count
        @peak_ties = 1
      elsif count == @max_queries
        @peak_ties += 1
      end
    end
  end

  # Query count breakdown comparing the first peak request on each side of a regressed route.
  class RouteExplanation
    attr_reader :before, :after, :changes

    def self.for_routes(before_report, after_report, routes, max_groups: EXPLAIN_MAX_GROUPS)
      targets = {}
      routes.each { |row| targets["#{row.http_method} #{row.route}"] = true if row.regressed? }
      return {} if targets.empty?

      before_peaks = collect_peaks(before_report.requests, targets)
      after_peaks = collect_peaks(after_report.requests, targets)
      out = {}
      targets.each_key do |key|
        b_peak = before_peaks[key]
        a_peak = after_peaks[key]
        out[key] = build(b_peak, a_peak, max_groups:) if b_peak && a_peak
      end
      out
    end

    def self.collect_peaks(requests, targets)
      peaks = {}
      requests.each do |req|
        next if req.incomplete?

        key = "#{req.method} #{req.route}"
        next unless targets[key]

        (peaks[key] ||= PeakSample.new).observe(req)
      end
      peaks
    end

    def self.build(before_peak, after_peak, max_groups: EXPLAIN_MAX_GROUPS)
      before_groups, before_unavail = count_query_groups(before_peak.request)
      after_groups, after_unavail = count_query_groups(after_peak.request)
      all_changes = diff_groups(before_groups, after_groups)
      displayed = all_changes[0, max_groups] || []
      overflow = all_changes[max_groups..] || []
      omitted = build_omitted(overflow, before_unavail, after_unavail)
      new(peak_info(before_peak), peak_info(after_peak), displayed, omitted)
    end

    def self.peak_info(peak)
      {
        "max_queries" => peak.max_queries,
        "requests" => peak.requests,
        "peak_ties" => peak.peak_ties
      }
    end

    def self.build_omitted(overflow, before_unavail, after_unavail)
      omitted_delta = 0
      overflow.each { |item| omitted_delta += item["delta"] }
      {
        "groups" => overflow.length,
        "delta" => omitted_delta,
        "gaps" => {
          "before_unavailable" => before_unavail,
          "after_unavailable" => after_unavail
        }
      }
    end

    def self.count_query_groups(req)
      groups = {}
      unavailable = 0
      req.query_samples.each do |sample|
        next if sample.tx_control?

        op = Sanitize.operation_ok(sample.operation)
        src = clean_source(sample.source)
        unavailable += 1 if src == "unavailable"
        key = "#{op}\t#{src}"
        groups[key] = (groups[key] || 0) + 1
      end
      [groups, unavailable]
    end

    def self.clean_source(source)
      cleaned = source.empty? ? "" : Sanitize.source_ok(source)
      cleaned.empty? ? "unavailable" : cleaned
    end

    def self.diff_groups(before_groups, after_groups)
      keys = union_keys(before_groups, after_groups)
      changes = []
      keys.each do |key|
        before_count = before_groups[key] || 0
        after_count = after_groups[key] || 0
        change = after_count - before_count
        next if change == 0

        op, src = key.split("\t", 2)
        changes << {
          "operation" => op,
          "source" => src,
          "before" => before_count,
          "after" => after_count,
          "delta" => change
        }
      end
      sort_changes(changes)
    end

    def self.union_keys(before_groups, after_groups)
      seen = {}
      keys = []
      [before_groups, after_groups].each do |groups|
        groups.each_key do |key|
          next if seen[key]

          seen[key] = true
          keys << key
        end
      end
      keys
    end

    def self.sort_changes(changes)
      changes.sort do |left, right|
        cmp = right["delta"].abs <=> left["delta"].abs
        cmp = left["operation"] <=> right["operation"] if cmp == 0
        cmp == 0 ? left["source"] <=> right["source"] : cmp
      end
    end

    def initialize(before_info, after_info, changes, omitted)
      @before = before_info
      @after = after_info
      @changes = changes
      @omitted = omitted
    end

    def delta = @after["max_queries"] - @before["max_queries"]
    def omitted_groups = @omitted["groups"]
    def omitted_delta = @omitted["delta"]
    def attribution_gaps = @omitted["gaps"]
    def unavailable? = attribution_gaps["before_unavailable"] > 0 || attribution_gaps["after_unavailable"] > 0

    def to_h
      {
        "basis" => "first_peak_request",
        "before" => @before,
        "after" => @after,
        "delta" => delta,
        "changes" => @changes,
        "omitted_groups" => omitted_groups,
        "omitted_delta" => omitted_delta,
        "attribution_gaps" => attribution_gaps
      }
    end
  end
end
