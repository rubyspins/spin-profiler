# Stand-ins for the hook points Road#run and Spinoff::Database#acquire would get.
# They show the exact call shapes and the host-side rules: default nil, capture the
# observer at span start, rescue StandardError, never pass objects.
# Neither real library requires spin_profiler.

class MiniRoad
  attr_reader :observer_errors

  def initialize
    @observer = nil
    @observer_errors = 0
  end

  # Boot-time registration; nil detaches. Spans already open finish on the sink that saw them start.
  def observer=(sink)
    @observer = sink
    unless sink.nil?
      begin
        sink.hello("road", "request,phase")
      rescue StandardError
        @observer_errors += 1
      end
    end
  end

  def observer = @observer

  # method and route template are known after routing; "(unmatched)" when nothing matched.
  def request(method, route, status)
    sink = @observer
    unless sink.nil?
      begin
        sink.request_start(method, route)
      rescue StandardError
        @observer_errors += 1
      end
    end
    yield
    finish(sink, status, status >= 500 ? "error" : "ok")
  rescue StandardError
    finish(sink, 500, "error")
    raise
  end

  def phase(name)
    sink = @observer
    unless sink.nil?
      begin
        sink.phase_start(name)
      rescue StandardError
        @observer_errors += 1
      end
    end
    begin
      yield
    ensure
      unless sink.nil?
        begin
          sink.phase_finish("ok")
        rescue StandardError
          @observer_errors += 1
        end
      end
    end
  end

  private

  def finish(sink, status, outcome)
    return if sink.nil?
    begin
      sink.request_finish(status, outcome)
    rescue StandardError
      @observer_errors += 1
    end
  end
end

class MiniDb
  attr_reader :observer_errors

  def initialize
    @observer = nil
    @observer_errors = 0
    @depth = 0
  end

  def observer=(sink)
    @observer = sink
    unless sink.nil?
      begin
        sink.hello("spinoff", "query,transaction,rows")
      rescue StandardError
        @observer_errors += 1
      end
    end
  end

  def observer = @observer

  # statement is a process-local id per cached SQL text; rows is -1 when unknown.
  def query(statement, operation, cache, rows, source = "")
    sink = @observer
    unless sink.nil?
      begin
        sink.query_start(statement, operation, cache, source)
      rescue StandardError
        @observer_errors += 1
      end
    end
    outcome = "ok"
    begin
      yield
    rescue StandardError
      outcome = "error"
      raise
    ensure
      unless sink.nil?
        begin
          sink.query_finish(outcome == "ok" ? rows : -1, outcome)
        rescue StandardError
          @observer_errors += 1
        end
      end
    end
  end

  def transaction(source = "")
    sink = @observer
    @depth += 1
    unless sink.nil?
      begin
        sink.transaction_start(@depth, source)
      rescue StandardError
        @observer_errors += 1
      end
    end
    outcome = "ok"
    begin
      yield
    rescue StandardError
      outcome = "rollback"
      raise
    ensure
      @depth -= 1
      unless sink.nil?
        begin
          sink.transaction_finish(outcome)
        rescue StandardError
          @observer_errors += 1
        end
      end
    end
  end
end
