require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.ruby_opts = ["--enable-frozen-string-literal"]
  t.libs << "lib" << "test"
  t.test_files = FileList["test/**/*_test.rb"]
  t.warning = false
end

task default: :test
