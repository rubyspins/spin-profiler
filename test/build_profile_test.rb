# frozen_string_literal: true

if RUBY_ENGINE == "spinel"
  puts "CRuby minitest (run bundle exec rake test)"
  exit 77
else
require "minitest/autorun"
require "stringio"
require "tmpdir"
require_relative "../lib/spin_profiler/cli"

class BuildProfileTest < Minitest::Test
  def profile(*args, timing: true)
    Dir.mktmpdir("build with spaces") do |dir|
      compiler = File.join(dir, "compiler")
      File.write(compiler, <<~SH)
        #!/bin/sh
        set -eu
        test "$1" = --strict-require
        test "$2" = --jobs=1
        test "$3" = --timing
        test "$4" = -I && test "$5" = "some lib"
        test "$7" = -o
        cat > "$8.tmp" <<'C'
        #line 20 "private.rb"
        static int sp___bam_x(void);
        static int sp___bam_x(void) {
        }
        static int _bmt_2(void) {
        }
        C
        sh "$SPINEL_SKIP_BUILD_IF" "$6" "$8.tmp" && exit 3
        printf abc > "$8"
        echo "spinel-timing: phase=codegen_program ms=1.4" >&2
        #{'echo "spinel-timing: phase=cc_total ms=12.5" >&2' if timing}
      SH
      File.chmod(0o700, compiler)
      out, err = StringIO.new, StringIO.new
      code = SpinProfiler::CLI.run(["build", "--spinel", compiler, "-I", "some lib", *args, __FILE__],
                                   stdout: out, stderr: err)
      [code, out.string, err.string]
    end
  end

  def test_one_build_excludes_line_map_and_prototypes
    status, out, err = profile("--format", "json", "--max-cc-ms", "12.5", "--max-binary-bytes", "3")
    assert_equal 0, status, err
    bytes = "static int sp___bam_x(void);\nstatic int sp___bam_x(void) {\n}\nstatic int _bmt_2(void) {\n}\n".bytesize
    assert_equal({"c_bytes" => bytes, "binary_bytes" => 3, "builtin_wrappers" => 1, "method_thunks" => 1,
                  "codegen_program_ms" => 1.4, "cc_total_ms" => 12.5, "exceeded" => []}, JSON.parse(out))
  end

  def test_failed_budgets_and_invalid_input
    status, out, err = profile("--max-c-bytes", "1", "--max-cc-ms", "12")
    assert_equal 1, status, err
    assert_includes out, "exceeded=c_bytes,cc_total_ms"
    assert_equal 2, profile("--max-c-bytes", "0").first
    assert_equal 2, profile(timing: false).first
    assert_equal 2, profile("--spinel", "/no/such/compiler").first
  end
end
end
