# frozen_string_literal: true

require_relative "lib/spin_profiler"

Gem::Specification.new do |spec|
  spec.name = "spin-profiler"
  spec.version = SpinProfiler::VERSION
  spec.authors = ["Ruby Spins"]
  spec.summary = "Experimental local request and query profiler for Road and Spinoff."
  spec.license = "MIT"
  spec.homepage = "https://github.com/rubyspins/spin-profiler"
  spec.metadata = {"source_code_uri" => spec.homepage, "rubygems_mfa_required" => "true"}
  spec.required_ruby_version = ">= 3.2"
  spec.files = [
    "README.md", "LICENSE",
    "docs/events.md",
    "docs/telemetry-export.md",
    "exe/spin-profiler",
    *Dir.glob("lib/**/*.rb", base: __dir__).sort
  ]
  spec.bindir = "exe"
  spec.executables = ["spin-profiler"]
  spec.require_paths = ["lib"]
end
