# frozen_string_literal: true

require "rake/testtask"
require "rdoc/task"

Rake::TestTask.new(:test) do |t|
  t.libs << "lib" << "test"
  t.test_files = FileList["test/*_test.rb"]
  t.warning = false
end

# rake rdoc writes the API reference to build/api; rubyspins.org/api/ shows the released one.
RDoc::Task.new do |t|
  t.main = "README.md"
  t.rdoc_dir = "build/api"
  t.rdoc_files.include("README.md", "lib/**/*.rb")
end

task default: :test
