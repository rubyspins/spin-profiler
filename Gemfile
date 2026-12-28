# frozen_string_literal: true

source "https://rubygems.org"

gemspec

group :development, :test do
  gem "minitest"
  gem "rake"
  # test/cruby/real_hosts_test.rb runs the profiler on the released gems.
  gem "rack"
  gem "spin-off", ">= 0.9.0"
  gem "spin-road", ">= 0.8.2"
  gem "sqlite3"
end

# bin/lint
group :lint do
  gem "spin-lint", "~> 0.1", require: false
end
