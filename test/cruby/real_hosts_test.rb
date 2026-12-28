# frozen_string_literal: true

# The profiler attached to the released spin-road and spin-off gems, not to examples/hosts.rb.
require "minitest/autorun"
require "tmpdir"
require "road"
require "rack/mock"
require "spinoff"
require "spin_profiler"

class RealHostsTest < Minitest::Test
  class App < Road
    class << self
      attr_accessor :db
    end

    get "/posts" do
      { comments: App.db[:posts].all.sum { |post| App.db[:comments].where(post_id: post["id"]).count } }
    end

    get "/posts/:id(int)" do |id|
      { title: App.db[:posts].where(id:).first["title"] }
    end
  end

  def setup
    @dir = Dir.mktmpdir
    @capture = File.join(@dir, "profile.jsonl")
    @db = Spinoff.sqlite(":memory:")
    @db.run("create table posts(id integer primary key, title text)")
    @db.run("create table comments(id integer primary key, post_id integer)")
    3.times do |i|
      @db[:posts].insert(title: "post #{i + 1}")
      @db[:comments].insert(post_id: i + 1)
    end
    App.db = @db
    @sink = SpinProfiler::Collector.new(capture_path: @capture)
    SpinProfiler.attach(@sink, road: App, db: @db)
  end

  def teardown
    SpinProfiler.detach(@sink, road: App, db: @db)
    App.db = nil
    @db.close
    FileUtils.remove_entry(@dir)
  end

  def get(path) = Rack::MockRequest.new(App).get(path)

  def test_a_request_with_its_query
    assert_equal 200, get("/posts/2?token=hunter2").status
    report = @sink.last_request
    assert_equal ["GET", "/posts/:id(int)", 200, 1], [report.method, report.route, report.status, report.query_count]
    assert_includes report.phases.map(&:name), "handler"
    refute report.incomplete?
    refute_includes File.read(@capture), "hunter2"
  end

  def test_n_plus_one
    SpinProfiler.assert_no_n_plus_one(@sink) { get("/posts/1") }
    error = assert_raises(SpinProfiler::AssertionError) do
      SpinProfiler.assert_no_n_plus_one(@sink) { get("/posts") }
    end
    assert_includes error.message, "GET /posts"
  end

  def test_detached_hosts_record_nothing
    SpinProfiler.detach(@sink, road: App, db: @db)
    before = @sink.events.length
    get("/posts/1")
    assert_equal before, @sink.events.length
  end
end
