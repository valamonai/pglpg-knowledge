# frozen_string_literal: true

require_relative "../examples/views"

# Each sample starts with a subject and a property. No preloaded question,
# decision or citation IDs are available to the lookup.
module ViewBenchmark
  DB = ViewExample::Database

  def self.measure(samples, expected, &lookup)
    raise "unexpected warmup result" unless lookup.call == expected

    counts = []
    controls = []
    queries = Set.new
    observer = lambda do |*args|
      data = args.last
      next if data[:cached] || %w[SCHEMA TRANSACTION].include?(data[:name])

      sql = data.fetch(:sql)
      counts[-1] += 1
      controls[-1] += 1 if sql.include?("statement_timeout")
      queries << :question if sql.include?("library_questions") && sql.include?("property_id") && sql.include?("subject_id")
      queries << :resolution if sql.include?("library_resolutions")
      queries << :selection if sql.include?("library_selections")
    end
    times = ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      Array.new(samples) do
        queries.clear
        counts << 0
        controls << 0
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        actual = lookup.call
        ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
        raise "incorrect read" unless actual == expected
        raise "incomplete lookup" unless queries.size == 3

        ms.round(3)
      end
    end
    sorted = times.sort
    median = (sorted[(samples - 1) / 2] + sorted[samples / 2]) / 2
    { median_ms: median.round(3), p95_ms: sorted[(samples * 0.95).ceil - 1],
      max_sql: counts.max, timeout_sql: controls.max, samples_ms: times }
  end

  def self.signature(facts)
    facts.map { |fact| [fact.claim, fact.resolution.id, fact.citations.map(&:id)] }.sort_by { |claim,| claim.id }
  end

  def self.read(history, samples)
    fixture = ViewExample::Fixture.new
    session = fixture.session
    subject = fixture.match
    original = fixture.report("original", property: :played_at, value: fixture.venue("Cedar Hill"))
    first = fixture.accept(fixture.support(original, "programme"))
    corrected = fixture.report("amendment", property: :played_at, value: fixture.venue("Oak Park"))
    second = fixture.accept(fixture.support(corrected, "notice"), action: :replace, reason: "Venue corrected")
    id = second.question_id
    events = [first, second]
    history.times do
      events << session.resolve(question_id: id, token: session.review(id).token, action: :dispute)
    end
    scopes = [5, 3].map.with_index do |value, index|
      key = "period-#{index}"
      observation = fixture.report(key, property: :injury_count, value:, qualifiers: { team: fixture.team, period: key })
      decision = fixture.accept(fixture.support(observation, "log-#{index}"))
      [observation.claim, decision.id, decision.citation_ids]
    end
    current = measure(samples, [[corrected.claim, second.id, second.citation_ids]]) do
      signature(session.views(subject:, property: :played_at).accepted)
    end
    earlier = measure(samples, [[original.claim, first.id, first.citation_ids]]) do
      signature(session.views(subject:, property: :played_at).accepted(as_of: first.decided_at))
    end
    counts = measure(samples, scopes.sort_by { |claim,| claim.id }) do
      signature(session.views(subject:, property: :injury_count).accepted)
    end
    timeline = measure(samples, events.map(&:id)) do
      session.views(subject:, property: :played_at).history.map { |entry| entry.decision.id }
    end
    { samples:, venue_decisions: events.size, current:, earlier:, counts:, timeline: }
  end

  def self.run(url, history, samples)
    DB.establish_connection(url)
    db = DB.lease_connection
    schema = "views_bench_#{SecureRandom.hex(8)}"
    db.create_schema(schema)
    begin
      db.schema_search_path = schema
      DecisionExample.create!(graph: ViewExample::Graph)
      DB.uncached { read(history, samples) }
    ensure
      db.schema_search_path = "public"
      db.drop_schema(schema)
    end
  ensure
    DB.remove_connection
  end
end

if $PROGRAM_NAME == __FILE__
  history = Integer(ENV.fetch("HISTORY", "8"))
  samples = Integer(ENV.fetch("SAMPLES", "20"))
  abort "use nonnegative history and at least one sample" if history.negative? || !samples.positive?
  puts JSON.pretty_generate(ViewBenchmark.run(ENV.fetch("PGLPG_KNOWLEDGE_BENCH_DATABASE_URL"), history, samples))
end
