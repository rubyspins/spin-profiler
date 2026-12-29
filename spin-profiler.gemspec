require_relative "lib/spin_profiler"

Gem::Specification.new do |spec|
  spec.name = "spin-profiler"
  spec.version = SpinProfiler::VERSION
  spec.authors = ["Ruby Spins"]
  spec.summary = "Local request and query profiler for Road and Spinoff."
  spec.license = "MIT"
  spec.homepage = "https://github.com/rubyspins/spin-profiler"
  spec.metadata = { "source_code_uri" => spec.homepage,
                   "changelog_uri" => "#{spec.homepage}/blob/main/CHANGELOG.md", "rubygems_mfa_required" => "true" }
  spec.required_ruby_version = ">= 3.4"
  spec.files = [
    "README.md", "LICENSE", "CHANGELOG.md",
    "spin.toml", "spin-profiler.rb", "spin_profiler.rb",
    "docs/ci-and-configuration.md",
    "docs/events.md",
    "docs/telemetry-export.md",
    "exe/spin-profiler",
    "examples/quickstart.rb",
    *Dir.glob("lib/**/*.rb", base: __dir__).sort,
    *Dir.glob("sig/**/*.rbs", base: __dir__).sort
  ]
  spec.bindir = "exe"
  spec.executables = ["spin-profiler"]
  spec.require_paths = ["lib"]
  # rbs -I sig validate checks the signatures in sig/ (CI runs it).
  spec.add_development_dependency "rbs", ">= 3.4", "< 5"
end
