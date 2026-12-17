# frozen_string_literal: true

require_relative "../../examples/questions"

RSpec.shared_context "scorecards" do
  def create_fixtures
    RecordingExample.create!
  end

  def drop_extra_tables; end

  before(:context) do
    url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"]
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" if url.to_s.empty?
    RecordingExample::Database.establish_connection(url)
  end

  after(:context) do
    RecordingExample::Database.remove_connection if RecordingExample::Database.connected?
  end

  around do |example|
    db = RecordingExample::Database
    if example.metadata[:concurrent]
      # Only drop fixtures after this example created all of them successfully.
      db.transaction { create_fixtures }
      begin
        example.run
      ensure
        db.transaction do
          drop_extra_tables
          db.lease_connection.drop_table(RecordingExample::Event.table_name)
          db.lease_connection.drop_table(RecordingExample::Row.table_name)
          db.lease_connection.execute("DROP FUNCTION score_assertions_immutable()")
          RecordingExample::Graph.storage.drop!
        end
      end
    else
      db.transaction do
        create_fixtures
        example.run
        raise ActiveRecord::Rollback
      end
    end
  end

  let(:graph) { RecordingExample::Graph }
  let(:db) { RecordingExample::Database }
  let(:rows) { RecordingExample::Row }
  let(:events) { RecordingExample::Event }
  let(:host) { RecordingExample::Host.new }
  let(:context) { graph.for(viewer: RecordingExample::Viewer.new("editor", 3, true)) }
  let(:session) { host.bind(context) }
  let(:reader) { host.bind(graph.for(viewer: RecordingExample::Viewer.new("reader", 1, false))) }
  let(:match_ref) { context.insert_node(:Match) }
  let(:team) { context.insert_node(:Concept) }
  let(:fields) { %w[teams[1].count teams[1].name period teams[1].count] }
  let(:revision) { add_card("card/v1") }
  let(:candidate) { count(5) }

  def add_card(key, level: 1, node_level: level)
    ref = context.insert_node(:SourceRevision, attrs: { level: node_level })
    host.sources[key] = RecordingExample::Source.new(ref, level)
    key
  end

  def count(value, subject: match_ref, team: self.team, period: "first half")
    TournamentExample::Vocabulary.build(subject:, property: :injury_count, value:,
                                         qualifiers: { team:, period: })
  end

  def input
    { statement: candidate, source_revision: revision, fields:, mapping: "league/v1",
      activity: "activity/1", extractor: "rules/v1" }
  end

  def record(**options) = session.record(**input.merge(options))
  def claim_count = context.match.node(:c, :CanonicalStatement).count
  def edges = context.match.node(:s, :SourceRevision).out(:ASSERTS, :c, edge: :e).return(:e).to_a
  def totals = [rows.count, events.count, claim_count, edges.size]

  def race(*inputs)
    bound = session
    ready = Queue.new
    release = Queue.new
    allow(RecordingExample::Policy).to receive(:authorize?).and_wrap_original do |method, request|
      if request.operation == :insert_node && !release.closed?
        ready << db.lease_connection.object_id
        release.pop(timeout: 8)
      end
      method.call(request)
    end
    workers = inputs.map do |args|
      Thread.new do
        db.connection_pool.with_connection { bound.record(**args) }
      rescue Pglpg::Knowledge::AccessDenied
        :refused
      end
    end
    connections = inputs.map { ready.pop(timeout: 5) }
    release.close
    results = workers.map(&:value)
    expect(connections.compact.uniq.size).to eq(inputs.length)
    results
  ensure
    release&.close
    workers&.each(&:join)
  end
end
