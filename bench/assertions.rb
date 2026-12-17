# frozen_string_literal: true

require "json"
require "securerandom"
require_relative "../examples/recording"

module AssertionBenchmark
  DB = RecordingExample::Database
  Full = RecordingExample::Viewer.new("scorer", 2, true)
  Reader = RecordingExample::Viewer.new("reader", 1, false)

  # Alternate physical layout for the identical application contract.
  class Nodes
    def insert(context, assertion, attrs:)
      writer = context.trusted_writer
      node = writer.insert_node(:Assertion, properties: { assertion_id: assertion.assertion_id.value.to_i }, attrs:)
      writer.insert_edge(:MADE, from: assertion.source, to: node, attrs:)
      writer.insert_edge(:STATES, from: node, to: assertion.claim, attrs:)
    end

    def endpoints(context, id)
      rows = context.match.node(:s, :SourceRevision).out(:MADE, :a, :Assertion, assertion_id: id.value.to_i)
                    .out(:STATES, :c).return(:s, :c).limit(2).to_a
      [rows.first[:s].ref, rows.first[:c].ref] if rows.one?
    end
  end

  NodeGraph = Pglpg::Graph.define(:score, connection_class: DB, visibility: RecordingExample::Policy,
                                  write_policy: RecordingExample::Policy,
                                  trusted_writer_allowed: ->(context) { context.viewer.writer }) do
    column :level, :integer, null: false, default: 1
    node :SourceRevision
    node :Match
    node :Venue
    node :Player
    node :Concept
    TournamentExample::Vocabulary.declare_on(self)
    node :Assertion do
      property :assertion_id, :integer, required: true
      key :assertion_id
    end
    edge :MADE, from: :SourceRevision, to: :Assertion
    edge :STATES, from: :Assertion, to: :CanonicalStatement
  end

  def self.fixture(context, host, matches)
    matches.times.flat_map do |m|
      match = context.insert_node(:Match)
      teams = Array.new(2) { context.insert_node(:Concept) }
      5.times.flat_map do |card|
        revision = "#{m}/#{card}"
        level = card == 4 ? 2 : 1
        host.sources[revision] = RecordingExample::Source.new(context.insert_node(:SourceRevision, attrs: { level: }), level)
        8.times.map do |slot|
          qualifiers = { team: teams.fetch(slot / 4), period: "period #{slot % 4}" }
          value = card == 4 && slot.zero? ? 3 : 5
          statement = TournamentExample::Vocabulary.build(subject: match, property: :injury_count, value:, qualifiers:)
          { source_revision: revision, statement:, fields: ["counts[#{slot}]", "period", "team"],
            mapping: "slot/#{slot}/v1", activity: "load/#{m}", extractor: "rules/v1" }
        end
      end
    end
  end

  def self.measure(inputs)
    sql = 0
    elapsed = []
    calls = []
    listener = lambda do |*args|
      payload = args.last
      sql += 1 unless payload[:cached] || payload[:name] == "SCHEMA"
    end
    records = ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
      inputs.map do |input|
        sql = 0
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result = yield input
        elapsed << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
        calls << sql
        result
      end
    end
    sorted = elapsed.sort
    percentile = ->(p) { sorted.fetch((sorted.size * p).ceil - 1).round(3) }
    [records, { samples: elapsed.size, median_ms: percentile.call(0.5), p95_ms: percentile.call(0.95), max_sql: calls.max }]
  end

  def self.sizes(db, graph)
    [graph.nodes_table, graph.edges_table, RecordingExample::Row.table_name, RecordingExample::Event.table_name].to_h do |name|
      table = db.quote(name.to_s)
      [name, { rows: db.select_value("SELECT count(*) FROM #{db.quote_table_name(name)}"),
               total_bytes: db.select_value("SELECT pg_total_relation_size(#{table})"),
               index_bytes: db.select_value("SELECT pg_indexes_size(#{table})") }]
    end
  end

  def self.run(url, graph, projection, matches)
    DB.establish_connection(url)
    db = DB.lease_connection
    schema = "assertion_bench_#{SecureRandom.hex(8)}"
    db.create_schema(schema)
    begin
      db.schema_search_path = schema
      RecordingExample.create!(graph:)
      host = RecordingExample::Host.new(projection:)
      context = graph.for(viewer: Full)
      viewer = host.bind(graph.for(viewer: Reader))
      session = host.bind(context)
      # The first complete match warms the same code paths for both layouts.
      inputs = fixture(context, host, matches + 1)
      warm = inputs.shift(40)
      warm.each { |params| session.assertion(session.record(**params).assertion_id) }
      records, writes = measure(inputs) { |params| session.record(**params) }
      reads, lookups = measure(records.shuffle(random: Random.new(41))) { |r| session.assertion(r.assertion_id) }
      raise "snapshot mismatch" unless reads.sort_by { |a| a.assertion_id.value.to_i } == records

      public_rows, filtered = measure(records) { |r| viewer.assertion(r.assertion_id) }
      expected = records.map { |r| host.sources.fetch(r.source_revision).level == 1 ? r : nil }
      raise "visibility mismatch" unless public_rows == expected
      raise "canonical mismatch" unless records.map(&:claim).uniq.size == 9 * matches

      storage = sizes(db, graph)
      elements = storage.fetch(graph.nodes_table)[:rows] + storage.fetch(graph.edges_table)[:rows]
      stats = { write: writes, read: lookups, scoped_read: filtered, storage:, graph_elements: elements,
                total_bytes: storage.values.sum { |row| row[:total_bytes] }, visible: public_rows.compact.size }
      [stats, records.map { |r| r.to_h.except(:claim, :created_at) }]
    ensure
      db.schema_search_path = "public"
      db.drop_schema(schema)
    end
  ensure
    DB.remove_connection
  end
end

if $PROGRAM_NAME == __FILE__
  url = ENV.fetch("PGLPG_KNOWLEDGE_BENCH_DATABASE_URL")
  count = Integer(ENV.fetch("MATCHES", "20"))
  abort "MATCHES must be positive" unless count.positive?
  edge, left = AssertionBenchmark.run(url, RecordingExample::Graph, Pglpg::Knowledge::KeyedEdges.new, count)
  node, right = AssertionBenchmark.run(url, AssertionBenchmark::NodeGraph, AssertionBenchmark::Nodes.new, count)
  abort "provenance mismatch" unless left == right
  puts JSON.pretty_generate(matches: count, provenance_parity: true, keyed_edges: edge, assertion_nodes: node)
end
