# The profiler attached to the released spin-road and spin-off gems, not to examples/hosts.rb.
require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"
require "road"
require "rack/mock"
require "spinoff"
require "spin_profiler"
require "spin_profiler/cli"

class RealHostsTest < Minitest::Test
  class App < Road
    class << self
      attr_accessor :db
    end

    get "/posts" do
      limit = (params["limit"] || "3").to_i
      posts = SpinProfiler.with_source("app/posts.rb:12") { App.db[:posts].limit(limit).all }
      total = SpinProfiler.with_source("app/posts.rb:14") do
        posts.sum { |post| App.db[:comments].where(post_id: post["id"]).count }
      end
      { comments: total }
    end

    get "/posts_batched" do
      limit = (params["limit"] || "3").to_i
      posts = SpinProfiler.with_source("app/posts.rb:20") { App.db[:posts].limit(limit).all }
      ids = posts.map { |post| post["id"] }
      counts = SpinProfiler.with_source("app/posts.rb:22") do
        ids.empty? ? 0 : App.db[:comments].where(post_id: ids).count
      end
      { comments: counts }
    end

    get "/posts_unlabelled" do
      limit = (params["limit"] || "3").to_i
      posts = App.db[:posts].limit(limit).all
      { comments: posts.sum { |post| App.db[:comments].where(post_id: post["id"]).count } }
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
    10.times do |i|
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

  def test_query_growth_fails_for_loop_and_passes_for_batched_real_hosts
    # Warm statement cache outside measured blocks, then measure pre-seeded sizes [1, 5, 10].
    get("/posts_batched?limit=1")
    val = SpinProfiler.assert_query_growth(@sink, sizes: [1, 5, 10]) do |n|
      res = get("/posts_batched?limit=#{n}")
      assert_equal 200, res.status
      n
    end
    assert_equal 10, val

    get("/posts?limit=1")
    err = assert_raises(SpinProfiler::AssertionError) do
      SpinProfiler.assert_query_growth(@sink, sizes: [1, 5, 10]) do |n|
        res = get("/posts?limit=#{n}")
        assert_equal 200, res.status
      end
    end
    assert_equal [2, 6, 11], err.result["counts"]
    assert_equal [5, 10], err.result["offending_sizes"]
  end

  def test_real_host_diff_explain_without_and_with_source_labels
    before_path = File.join(@dir, "before_unlabelled.jsonl")
    after_path = File.join(@dir, "after_unlabelled.jsonl")
    SpinProfiler.detach(@sink, road: App, db: @db)

    # 1. Without source labels: explain reports unavailable and shows opt-in source hint.
    s_before = SpinProfiler::Collector.new(capture_path: before_path)
    SpinProfiler.attach(s_before, road: App, db: @db)
    get("/posts_unlabelled?limit=1")
    SpinProfiler.detach(s_before, road: App, db: @db)

    s_after = SpinProfiler::Collector.new(capture_path: after_path)
    SpinProfiler.attach(s_after, road: App, db: @db)
    get("/posts_unlabelled?limit=4")
    SpinProfiler.detach(s_after, road: App, db: @db)

    out = StringIO.new
    err = StringIO.new
    code = SpinProfiler::CLI.run(["diff", "--explain", before_path, after_path], stdout: out, stderr: err)
    assert_equal 0, code, err.string
    assert_includes out.string, "GET /posts_unlabelled  max queries 2 -> 5 (+3)"
    assert_includes out.string, "+3  select  unavailable  2 -> 5"
    assert_includes out.string, "Hint: some queries have source=unavailable."

    # 2. With explicit SpinProfiler.with_source labels: explain pinpoints app/posts.rb:14.
    before_lbl = File.join(@dir, "before_labelled.jsonl")
    after_lbl = File.join(@dir, "after_labelled.jsonl")
    sb = SpinProfiler::Collector.new(capture_path: before_lbl)
    SpinProfiler.attach(sb, road: App, db: @db)
    get("/posts?limit=1")
    SpinProfiler.detach(sb, road: App, db: @db)

    sa = SpinProfiler::Collector.new(capture_path: after_lbl)
    SpinProfiler.attach(sa, road: App, db: @db)
    get("/posts?limit=4")
    SpinProfiler.detach(sa, road: App, db: @db)

    out2 = StringIO.new
    err2 = StringIO.new
    code2 = SpinProfiler::CLI.run(["diff", "--explain", before_lbl, after_lbl], stdout: out2, stderr: err2)
    assert_equal 0, code2, err2.string
    assert_includes out2.string, "+3  select  app/posts.rb:14  1 -> 4"
    refute_includes out2.string, "Hint: some queries have source=unavailable."
  end

  def test_real_host_diff_explain_with_capture_source_opt_in
    root = File.expand_path("../..", __dir__)
    before_path = File.join(@dir, "before_captured.jsonl")
    after_path = File.join(@dir, "after_captured.jsonl")
    SpinProfiler.detach(@sink, road: App, db: @db)

    sb = SpinProfiler::Collector.new(capture_path: before_path, capture_source: true, app_root: root)
    SpinProfiler.attach(sb, road: App, db: @db)
    get("/posts_unlabelled?limit=1")
    SpinProfiler.detach(sb, road: App, db: @db)

    sa = SpinProfiler::Collector.new(capture_path: after_path, capture_source: true, app_root: root)
    SpinProfiler.attach(sa, road: App, db: @db)
    get("/posts_unlabelled?limit=4")
    SpinProfiler.detach(sa, road: App, db: @db)

    out_txt = StringIO.new
    err_txt = StringIO.new
    code = SpinProfiler::CLI.run(["diff", "--explain", before_path, after_path], stdout: out_txt, stderr: err_txt)
    assert_equal 0, code, err_txt.string
    assert_match(%r{\+3\s+select\s+test/cruby/real_hosts_test\.rb:\d+\s+1 -> 4}, out_txt.string)
    refute_includes out_txt.string, root
    refute_includes out_txt.string, "Hint: some queries have source=unavailable."

    out_json = StringIO.new
    code_j = SpinProfiler::CLI.run(["diff", "--explain", "--format", "json", before_path, after_path], stdout: out_json, stderr: StringIO.new)
    assert_equal 0, code_j
    expl = JSON.parse(out_json.string)["regressions"][0]["explanation"]
    assert_equal({ "before_unavailable" => 0, "after_unavailable" => 0 }, expl["attribution_gaps"])
    assert_match(%r{\Atest/cruby/real_hosts_test\.rb:\d+\z}, expl["changes"][0]["source"])
  end

  def test_detached_hosts_record_nothing
    SpinProfiler.detach(@sink, road: App, db: @db)
    before = @sink.events.length
    get("/posts/1")
    assert_equal before, @sink.events.length
  end
end
