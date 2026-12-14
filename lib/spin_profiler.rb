# Experimental. Contract v1: see docs/events.md. No dependencies, no metaprogramming.
module SpinProfiler
  VERSION = "0.0.1"
  SCHEMA = 1

  METHODS = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
  OPERATIONS = ["select", "insert", "update", "delete", "begin", "commit", "rollback", "savepoint", "ddl", "pragma"]
  CACHES = ["hit", "miss", "temporary"]
  OUTCOMES = ["ok", "error", "rollback", "halted"]

  # Microsecond monotonic clock. Tests subclass it.
  class Clock
    def now_us
      (Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1_000_000).to_i
    end
  end

  # One normalized record. "" and -1 mean absent or unknown.
  class Event
    attr_reader :kind, :lane, :span, :parent, :t, :dur, :method, :route, :name, :status,
                :operation, :statement, :rows, :cache, :depth, :source, :outcome
    attr_writer :dur

    def initialize(kind, lane, span, parent, t)
      @kind = kind
      @lane = lane
      @span = span
      @parent = parent
      @t = t
      @dur = -1
      @method = ""
      @route = ""
      @name = ""
      @status = 0
      @operation = ""
      @statement = -1
      @rows = -1
      @cache = ""
      @depth = 0
      @source = ""
      @outcome = ""
    end

    def fill(method, route, name, status, operation, statement, rows, cache, depth, source, outcome)
      @method = method
      @route = route
      @name = name
      @status = status
      @operation = operation
      @statement = statement
      @rows = rows
      @cache = cache
      @depth = depth
      @source = source
      @outcome = outcome
      self
    end

    # One JSON object, fixed key order; absent fields are left out.
    def to_json(run, pid)
      s = "{\"v\":#{SCHEMA},\"kind\":\"#{@kind}\",\"run\":\"#{run}\",\"pid\":#{pid},\"lane\":#{@lane}"
      s += ",\"span\":#{@span},\"parent\":#{@parent},\"t\":#{@t}"
      s += ",\"dur\":#{@dur}" if @dur >= 0
      s += ",\"method\":\"#{@method}\"" unless @method.empty?
      s += ",\"route\":\"#{@route}\"" unless @route.empty?
      s += ",\"name\":\"#{@name}\"" unless @name.empty?
      s += ",\"status\":#{@status}" if @status > 0
      s += ",\"operation\":\"#{@operation}\"" unless @operation.empty?
      s += ",\"statement\":#{@statement}" if @statement >= 0
      s += ",\"rows\":#{@rows}" if @rows >= 0
      s += ",\"cache\":\"#{@cache}\"" unless @cache.empty?
      s += ",\"depth\":#{@depth}" if @depth > 0
      s += ",\"source\":\"#{@source}\"" unless @source.empty?
      s += ",\"outcome\":\"#{@outcome}\"" unless @outcome.empty?
      s + "}"
    end
  end

  class Open
    attr_reader :span, :kind, :t, :method, :route, :name, :operation, :statement, :cache, :depth, :source

    def initialize(span, kind, t, method, route, name, operation, statement, cache, depth, source)
      @span = span
      @kind = kind
      @t = t
      @method = method
      @route = route
      @name = name
      @operation = operation
      @statement = statement
      @cache = cache
      @depth = depth
      @source = source
    end
  end

  # Open spans of one worker (thread or fiber).
  class Lane
    attr_reader :id, :stack
    attr_accessor :next_span

    def initialize(id)
      @id = id
      @stack = []
      @next_span = 1
    end
  end

  # The one optional observer a host holds. It owns correlation: hosts pass only
  # allowlisted scalars, never requests, statements, SQL or handles.
  class Sink
    attr_reader :run, :pid, :dropped, :orphans, :skipped, :internal_errors

    def initialize(clock = Clock.new, run = "run", pid = 0, capacity = 10_000)
      @clock = clock
      @run = run
      @pid = pid
      @capacity = capacity
      @origin = clock.now_us
      @events = []
      @lanes = {}
      @lane_ids = 0
      @busy = false
      @dropped = 0
      @orphans = 0
      @skipped = 0
      @internal_errors = 0
    end

    def events = @events

    # Subclasses see each event once it is recorded. The hook may call an instrumented
    # host: those nested callbacks are skipped, not recorded.
    def on_event(event)
    end

    # Call in a forked child: drops events and open spans, keeps the configuration.
    def reset_after_fork(run, pid)
      @run = run
      @pid = pid
      @events = []
      @lanes = {}
      @lane_ids = 0
      @origin = @clock.now_us
      @dropped = 0
      @orphans = 0
      @skipped = 0
      @internal_errors = 0
      nil
    end

    def hello(host, capabilities)
      guard do
        e = Event.new("hello", 0, 0, 0, elapsed)
        e.fill("", "", clean(host + ":" + capabilities), 0, "", -1, -1, "", 0, "", "")
        record(e)
      end
    end

    def request_start(method, route)
      guard do
        m = METHODS.include?(method) ? method : "OTHER"
        open_span("request", m, clean(route_ok(route)), "", "", -1, "", 0, "")
      end
    end

    def request_finish(status, outcome)
      guard { close_span("request", status, -1, outcome) }
    end

    def phase_start(name)
      guard { open_span("phase", "", "", clean(name), "", -1, "", 0, "") }
    end

    def phase_finish(outcome)
      guard { close_span("phase", 0, -1, outcome) }
    end

    def query_start(statement, operation, cache, source)
      guard do
        op = OPERATIONS.include?(operation) ? operation : "other"
        c = CACHES.include?(cache) ? cache : "unknown"
        open_span("query", "", "", "", op, statement, c, 0, source_ok(source))
      end
    end

    def query_finish(rows, outcome)
      guard { close_span("query", 0, rows, outcome) }
    end

    def transaction_start(depth, source)
      guard { open_span("transaction", "", "", "", "", -1, "", depth, source_ok(source)) }
    end

    def transaction_finish(outcome)
      guard { close_span("transaction", 0, -1, outcome) }
    end

    # Ends every open span as "incomplete" (detach, shutdown, abandoned request).
    def close_open
      @lanes.each_value do |lane|
        close_span_in(lane, lane.stack.length, "incomplete", 0, -1)
      end
      nil
    end

    def to_jsonl
      @events.map { |e| e.to_json(@run, @pid) }.join("\n") + "\n"
    end

    private

    def guard
      if @busy
        @skipped += 1
        return nil
      end
      @busy = true
      begin
        yield
      rescue StandardError
        @internal_errors += 1
      ensure
        @busy = false
      end
      nil
    end

    def elapsed = @clock.now_us - @origin

    def lane
      key = RUBY_ENGINE == "spinel" ? 0 : Fiber.current.object_id
      found = @lanes[key]
      return found if found
      @lane_ids += 1
      @lanes[key] = Lane.new(@lane_ids)
    end

    def open_span(kind, method, route, name, operation, statement, cache, depth, source)
      ln = lane
      parent = ln.stack.empty? ? 0 : ln.stack.last.span
      # A request opening inside an open request means the first one never finished.
      if kind == "request"
        i = 0
        i += 1 while i < ln.stack.length && ln.stack[i].kind != "request"
        close_span_in(ln, ln.stack.length - i, "incomplete", 0, -1) if i < ln.stack.length
        parent = 0
      end
      id = ln.next_span
      ln.next_span += 1
      t = elapsed
      ln.stack << Open.new(id, kind, t, method, route, name, operation, statement, cache, depth, source)
      e = Event.new(kind + ".start", ln.id, id, parent, t)
      e.fill(method, route, name, 0, operation, statement, -1, cache, depth, source, "")
      record(e)
    end

    def close_span(kind, status, rows, outcome)
      ln = lane
      i = ln.stack.length - 1
      i -= 1 while i >= 0 && ln.stack[i].kind != kind
      if i < 0
        @orphans += 1
        return
      end
      close_span_in(ln, ln.stack.length - 1 - i, "incomplete", 0, -1)
      finish_top(ln, status, rows, outcome_ok(outcome))
    end

    # Closes the top count spans as abandoned.
    def close_span_in(ln, count, outcome, status, rows)
      count.times { finish_top(ln, status, rows, outcome) }
    end

    def finish_top(ln, status, rows, outcome)
      o = ln.stack.pop
      parent = ln.stack.empty? ? 0 : ln.stack.last.span
      t = elapsed
      e = Event.new(o.kind + ".finish", ln.id, o.span, parent, t)
      e.fill(o.method, o.route, o.name, status, o.operation, o.statement, rows, o.cache, o.depth, o.source, outcome)
      e.dur = t - o.t
      record(e)
    end

    def record(e)
      if @events.length >= @capacity
        @events.shift
        @dropped += 1
      end
      @events << e
      on_event(e)
    end

    def outcome_ok(outcome) = OUTCOMES.include?(outcome) ? outcome : "unknown"

    # Printable ASCII, at most 128 characters; anything else is cut. Hosts pass
    # route templates and phase names, never raw request values.
    def clean(text)
      out = ""
      text.each_char do |ch|
        b = ch.ord
        break if out.length >= 128
        out += ch if b >= 32 && b < 127 && ch != "\"" && ch != "\\"
      end
      out
    end

    # A template never carries a query string or fragment; cut at the first one.
    def route_ok(text)
      i = 0
      i += 1 while i < text.length && text[i] != "?" && text[i] != "#"
      text[0, i]
    end

    # Project-relative "file:line" only: no absolute path, no parent traversal.
    def source_ok(text)
      return "" if text.start_with?("/") || text.include?("..") || text.include?(":\\")
      clean(text)
    end
  end
end
