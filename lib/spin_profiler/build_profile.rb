# frozen_string_literal: true

require "json"
require "open3"
require "optparse"
require "tmpdir"

module SpinProfiler
  # CRuby CLI only. Measure the exact C given to cc in one native build.
  module BuildProfile
    # Phases of Spinel's type analysis, with the rounds it took. An older Spinel prints none of them.
    ANALYSIS = %w[analysis analysis_fixpoint analysis_renarrow].freeze

    module_function

    def run(argv, out, err)
      compiler = ENV["SPINEL_ROOT"] ? File.join(ENV["SPINEL_ROOT"], "bin/spinel") : "spinel"
      flags = ["--strict-require", "--jobs=1", "--timing"]
      format = "text"
      limits = {}
      parser = OptionParser.new do |o|
        o.banner = "Usage: spin-profiler build [options] FILE"
        o.on("--spinel PATH", "Spinel executable") { |v| compiler = v }
        o.on("-I DIR", "Add a require path (repeatable)") { |v| flags.push("-I", v) }
        o.on("--rbs DIR", "Give Spinel the signatures of a directory (repeatable)") { |v| flags.push("--rbs", v) }
        o.on("-f", "--format FORMAT", %w[text json], "text or json") { |v| format = v }
        o.on("--max-c-bytes N", Integer) { |v| limits[:c_bytes] = v }
        o.on("--max-binary-bytes N", Integer) { |v| limits[:binary_bytes] = v }
        o.on("--max-cc-ms N", Float) { |v| limits[:cc_total_ms] = v }
        o.on("--max-analysis-ms N", Float) { |v| limits[:analysis_ms] = v }
        o.on("-h", "--help") do
          out.puts o
          return 0
        end
      end
      parser.parse!(argv)
      raise ArgumentError, parser.banner unless argv.size == 1 && File.file?(argv.first)
      raise ArgumentError, "budgets must be positive" unless limits.values.all? { |n| n.positive? && n.finite? }

      stats = measure(compiler, flags, File.expand_path(argv.first))
      raise ArgumentError, "this Spinel does not time its analysis" if limits.key?(:analysis_ms) && !stats.key?(:analysis_ms)

      stats[:exceeded] = limits.keys.select { |key| stats.fetch(key) > limits[key] }
      if format == "json"
        out.puts JSON.generate(stats)
      else
        stats.each { |k, v| out.puts "#{k}=#{Array(v).join(",")}" }
      end
      stats[:exceeded].empty? ? 0 : 1
    rescue OptionParser::ParseError, ArgumentError, SystemCallError, IOError => e
      err.puts "spin-profiler build: #{e.message}"
      2
    end

    def measure(compiler, flags, source)
      Dir.mktmpdir("spin-profiler") do |dir|
        hook = File.join(dir, "capture.sh")
        binary = File.join(dir, "app")
        c = File.join(dir, "capture.c")
        # A nonzero hook status tells Spinel to continue compiling.
        File.write(hook, "cp \"$2\" \"$SPIN_PROFILE_C\"\nexit 1\n")
        env = { "SPINEL_SKIP_BUILD_IF" => hook, "SPIN_PROFILE_C" => c }
        _, log, status = Open3.capture3(env, compiler, *flags, source, "-o", binary)
        raise IOError, "compile failed\n#{log.lines.last(5).join}" unless status.success?
        raise IOError, "missing generated C or binary" unless File.file?(c) && File.file?(binary)

        stats = { binary_bytes: File.size(binary), c_bytes: 0, builtin_wrappers: 0, method_thunks: 0 }
        File.foreach(c, mode: "rb") do |line|
          next if line.start_with?("#line")

          stats[:c_bytes] += line.bytesize
          next unless line.start_with?("static ") && line.rstrip.end_with?(") {")

          stats[:builtin_wrappers] += 1 if line.match?(/\bsp___bam_\w+\(/)
          stats[:method_thunks] += 1 if line.match?(/\b_bmt_\w+\(/)
        end
        %w[codegen_program cc_total].each do |phase|
          ms = log[/^spinel-timing: phase=#{phase} ms=(\d+(?:\.\d+)?)\b/, 1]
          raise IOError, "missing #{phase} timing" unless ms

          stats[:"#{phase}_ms"] = Float(ms)
        end
        stats.merge(analysis_times(log))
      end
    end

    def analysis_times(log)
      ANALYSIS.each_with_object({}) do |phase, times|
        match = log.match(/^spinel-timing: phase=#{phase} ms=(\d+(?:\.\d+)?)(?: rounds=(\d+))?/)
        next unless match

        times[:"#{phase}_ms"] = Float(match[1])
        times[:"#{phase}_rounds"] = Integer(match[2]) if match[2]
      end
    end
  end
end
