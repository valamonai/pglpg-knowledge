# frozen_string_literal: true

require_relative "queue_fixture"

# This uses the real assertion, graph, question and audience tables. Keep
# fixture creation and initial projection builds out of warm read timings.
module QueueBenchmark
  DB = QueueExample::Database
  LEVELS = [3, 1].freeze

  def self.elapsed
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
  end

  def self.measure(samples, &operation)
    result = operation.call
    counts = []
    control = []
    queries = {}
    observer = lambda do |*args|
      data = args.last
      next if data[:cached] || %w[SCHEMA TRANSACTION].include?(data[:name])

      counts[-1] += 1
      control[-1] += 1 if data[:sql].include?("statement_timeout")
      sql = data[:sql]
      queries[sql] ||= data[:type_casted_binds] if sql.include?("score_queue") && sql.start_with?("SELECT")
    end
    durations = ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      Array.new(samples) do
        counts << 0
        control << 0
        latest = nil
        ms = elapsed { latest = operation.call }
        raise "unstable result" unless latest == result

        ms.round(3)
      end
    end
    sorted = durations.sort
    plans = queries.filter_map do |sql, binds|
      next if sql.include?("one AS one")

      pg = DB.lease_connection.raw_connection
      pg.exec_params("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) #{sql}", binds).getvalue(0, 0).then { |value| JSON.parse(value).first }
    end
    median = (sorted[(samples - 1) / 2] + sorted[samples / 2]) / 2
    { median_ms: median.round(3), p95_ms: sorted[(samples * 0.95).ceil - 1],
      max_sql: counts.max, timeout_sql: control.max, samples_ms: durations, plans: }
  end

  def self.read(n, level, samples)
    session = QueueFixture.session(n, level)
    expected = Pglpg::Knowledge::QueueSummary.new(8*n, 8*n - 1, level == 3 ? n : n - n/5)
    raise "summary mismatch" unless session.questions.summary == expected

    queue = session.questions.pending
    page = queue.page(1).per(25)
    items = page.to_a
    raise "unexpected page" unless items.size == 25 && items == QueueFixture.session(n, level, indexed: false).questions.pending.per(25).to_a
    raise "wrong detail" unless queue.find(items.first.id) == items.first
    raise "wrong count" unless queue.count == expected.pending

    raise "ID page mismatch" unless page.ids == items.map(&:id)
    ids = measure(samples) { page.ids }
    list = measure(samples) { page.to_a }
    count = measure(samples) { queue.count }
    # These bounds apply to the fixed 25-row fixture with one rival per match.
    raise "unexpected queue query growth" if ids[:max_sql] > 3 || count[:max_sql] > 3 || list[:max_sql] - list[:timeout_sql] > 130

    { summary: expected.to_h, ids:, page: list, count: }
  end

  def self.run(url, n, samples)
    DB.establish_connection(url)
    db = DB.lease_connection
    schema = "queue_bench_#{SecureRandom.hex(8)}"
    db.create_schema(schema)
    begin
      db.schema_search_path = schema
      setup = elapsed { DB.transaction { QueueFixture.load(db, n) } }
      %w[nodes edges questions memberships contributions assertions].each do |name|
        db.execute("VACUUM ANALYZE score_#{name}")
      end
      refresh = LEVELS.to_h do |level|
        session = QueueFixture.session(n, level)
        [level, elapsed { session.refresh_queue! }]
      end
      db.execute("VACUUM ANALYZE score_queue")
      begin
        QueueFixture.session(n, 0)
        raise "expected project denial"
      rescue Pglpg::Knowledge::AccessDenied
        # A viewer without a project grant cannot even open a session.
      end
      counts = %w[questions contributions memberships assertions queue].to_h do |name|
        [name, db.select_value("SELECT count(*) FROM score_#{name}")]
      end
      raise "fixture mismatch" unless counts.values == [8*n, 40*n, 9*n, 40*n, 16*n]

      { matches: n, rows: counts, setup_ms: setup, refresh_ms: refresh, samples:,
        levels: LEVELS.to_h { |level| [level, read(n, level, samples)] } }
    ensure
      db.schema_search_path = "public"
      db.drop_schema(schema)
    end
  ensure
    DB.remove_connection
  end
end

if $PROGRAM_NAME == __FILE__
  n = Integer(ENV.fetch("MATCHES", "10"))
  samples = Integer(ENV.fetch("SAMPLES", "20"))
  abort "use at least four matches and one sample" if n < 4 || !samples.positive?
  puts JSON.pretty_generate(QueueBenchmark.run(ENV.fetch("PGLPG_KNOWLEDGE_BENCH_DATABASE_URL"), n, samples))
end
