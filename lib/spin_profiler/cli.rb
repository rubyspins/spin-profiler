# CRuby CLI for spin-profiler.
require "optparse"
require_relative "report"

module SpinProfiler
  class CLI
    USAGE = <<~TEXT
      Usage: spin-profiler <command> [options] [path]

      Commands:
        report [--format text|json] [--pretty] [--max-bytes N] [PATH]
                                   Report requests from a saved local JSONL capture (or stdin).
        version                    Print gem version.
        help                       Show this help.
    TEXT

    def self.run(argv, stdout: $stdout, stderr: $stderr, stdin: $stdin)
      new(stdout: stdout, stderr: stderr, stdin: stdin).run(argv.dup)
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
      when "report"
        run_report(argv)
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
                 Report.from_io(@stdin, max_bytes: max_bytes)
               else
                 Report.from_file(path, max_bytes: max_bytes)
               end

      if format == "json"
        @stdout.puts report.to_json(pretty: pretty)
      else
        @stdout.print report.to_text
      end
      0
    rescue SystemCallError, IOError => e
      @stderr.puts "spin-profiler: cannot read capture: #{e.message}"
      2
    end
  end
end
