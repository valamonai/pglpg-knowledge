# frozen_string_literal: true

require_relative "../examples/views"

# Same venue groups and two extra candidates as the original two-hop driver.
# The 266-match group extends it to the hub workload. All writes use the
# published host interfaces and every measured call starts at one match.
module AcceptedBenchmark
  DB = ViewExample::Database

  class Tournament < ViewExample::Fixture
    attr_writer :match

    def seed(size)
      @venue = venue("Hall #{size}")
      @expected = []
      (size + 2).times do |i|
        self.match = context.insert_node(:Match)
        key = "match-#{size}-#{i}"
        level = i % 5 == 4 ? 3 : 1
        item = report(key, property: :played_at, value: @venue, level:)
        next if i == 1

        accept(support(item, "register-#{key}"))
        if i == 2
          correction = report("fixed-#{key}", property: :played_at, value: venue("Other #{size}"))
          accept(support(correction, "notice-#{key}"), action: :replace, reason: "Corrected venue")
        else
          @expected << [match, level]
        end
      end
      self.match = @expected.first.first
    end

    def viewer(level)
      user = ReferenceExample::Viewer.new("reader", level, false)
      @reader = ViewExample::Graph.for(viewer: user)
      @session = library.bind(@reader, registry: ViewExample::Review)
      @visible = @expected.filter_map { |ref, required| ref if level >= required }
    end

    def expected(cap)
      [@venue, @visible.take(cap), @visible.size > cap]
    end

    def venue_for(subject)
      facts = session.views(subject:, property: :played_at).accepted
      complete(facts.sole).value unless facts.empty?
    end

    def complete(fact)
      raise "incomplete result" unless fact.citations.one? && fact.assertions.one? && fact.resolution

      fact
    end

    def two_hops(method, cap)
      DB.transaction(isolation: :repeatable_read) do
        site = venue_for(match)
        rows = @reader.match.node(:venue, ref: site).in(:OBJECT_Venue, :c)
                      .out(:SUBJECT_Match, :m).return(:m).limit(501).to_a
        raise "reverse frontier too large" if rows.size > 500

        peers = rows.map { |row| row.fetch(:m).ref }.uniq.sort_by(&:id)
        if method == :batch
          page = session.accepted_facts(subjects: peers, property: :played_at, object: site, limit: cap)
          [site, page.facts.map { |fact| complete(fact).subject }, page.overflow?]
        else
          matches = []
          peers.each do |ref|
            matches << ref if ref == match || venue_for(ref) == site
            break if matches.size > cap
          end
          [site, matches.take(cap), matches.size > cap]
        end
      end
    end
  end

  def self.rss
    Integer(IO.popen(["ps", "-o", "rss=", "-p", Process.pid.to_s], &:read).strip)
  end

  def self.measure(rounds, expected)
    raise "incorrect warmup" unless yield == expected

    counts = []
    controls = []
    probe = lambda do |*args|
      payload = args.last
      next if payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name])

      counts[-1] += 1
      controls[-1] += 1 if payload.fetch(:sql).include?("statement_timeout")
    end
    before = rss
    times = ActiveSupport::Notifications.subscribed(probe, "sql.active_record") do
      Array.new(rounds) do
        counts << 0
        controls << 0
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result = yield
        duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
        raise "wrong result or overflow" unless result == expected

        duration * 1000
      end
    end
    sorted = times.sort
    { p95_ms: sorted[(rounds * 0.95).ceil - 1].round(2), median_ms: sorted[(rounds - 1) / 2].round(2),
      max_sql: counts.max, timeout_sql: controls.max, per_second: (1000 * rounds / times.sum).round(2),
      rss_kib: [before, rss], samples_ms: times.map { |n| n.round(2) } }
  end

  # Retain plan shapes only. The SQL, binds and result rows stay in the process.
  def self.shape(plan)
    fields = plan.slice("Node Type", "Relation Name", "Index Name", "Plan Rows", "Total Cost")
    fields.merge("Plans" => plan.fetch("Plans", []).map { |child| shape(child) })
  end

  def self.plans(db)
    selects = {}
    capture = lambda do |*args|
      payload = args.last
      sql = payload.fetch(:sql)
      next unless sql.start_with?("SELECT") && sql.include?(" IN (") && !payload[:cached]

      selects[sql] ||= payload.fetch(:binds)
    end
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { yield }
    selects.keys.map do |sql|
      plan = db.exec_query("EXPLAIN (FORMAT JSON) #{sql}", "Plan", selects.fetch(sql)).rows[0][0]
      shape(JSON.parse(plan).first.fetch("Plan"))
    end
  end

  def self.run(url, sizes, rounds, modes)
    DB.establish_connection(url)
    db = DB.lease_connection
    schema = "accepted_bench_#{SecureRandom.hex(8)}"
    db.create_schema(schema)
    results = []
    plans = {}
    begin
      db.schema_search_path = schema
      DecisionExample.create!(graph: ViewExample::Graph)
      DB.uncached do
        sizes.each do |size|
          tournament = Tournament.new
          tournament.seed(size)
          db.tables.each { |t| db.execute("ANALYZE #{db.quote_table_name(t)}") }
          [3, 1].each do |level|
            tournament.viewer(level)
            (size >= 50 ? [49, 500] : [500]).each do |cap|
              expected = tournament.expected(cap)
              modes.each do |mode|
                metric = measure(rounds, expected) { tournament.two_hops(mode, cap) }
                row = metric.merge(matches: size, level:, cap:, method: mode, returned: expected[1].size, overflow: expected[2])
                results << row
                warn row.except(:samples_ms).inspect
              end
            end
            next unless size == sizes.last

            plans[level] = plans(db) { tournament.two_hops(:batch, 500) }
          end
        end
      end
      bytes = db.select_value("SELECT sum(pg_total_relation_size(relid)) FROM pg_stat_user_tables WHERE schemaname = current_schema()")
      { rounds:, results:, storage_bytes: bytes.to_i, plans: }
    ensure
      db.schema_search_path = "public"
      db.drop_schema(schema)
    end
  ensure
    DB.remove_connection
  end
end

if $PROGRAM_NAME == __FILE__
  rounds = Integer(ENV.fetch("SAMPLES", "20"))
  sizes = ENV.fetch("GROUPS_K12", "10,25,50,100,266").split(",").map { |n| Integer(n) }
  abort "invalid sample count or size" unless rounds.positive? && sizes.any? && sizes.all? { |n| n.between?(3, 498) }
  modes = ENV["BATCH_ONLY"] == "1" ? [:batch] : %i[serial batch]
  puts JSON.generate(AcceptedBenchmark.run(ENV.fetch("PGLPG_KNOWLEDGE_BENCH_DATABASE_URL"), sizes, rounds, modes))
end
