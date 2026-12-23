# frozen_string_literal: true

require_relative "tournament"

module RecordingExample
  class Database < ActiveRecord::Base
    self.abstract_class = true
  end

  class Row < Database
    self.table_name = "score_assertions"
  end

  class Event < Database
    self.table_name = "score_events"
  end

  Viewer = Data.define(:id, :level, :writer)
  Source = Data.define(:ref, :level)
  module Policy
    def self.node(table, viewer) = table[:level].lteq(viewer.level)
    def self.edge(table, viewer) = table[:level].lteq(viewer.level)
    def self.authorize?(request) = request.viewer.writer && request.attrs.fetch(:level, 1) <= request.viewer.level
  end

  Graph = Pglpg::Graph.define(:score, connection_class: Database, visibility: Policy, write_policy: Policy,
                              trusted_writer_allowed: ->(context) { context.viewer.writer }) do
    column :level, :integer, null: false, default: 1
    node :SourceRevision
    node :Match
    node :Player
    node :Venue
    node :Concept
    TournamentExample::Vocabulary.declare_on(self)
    edge :ASSERTS, from: :SourceRevision, to: :CanonicalStatement do
      property :assertion_id, :integer, required: true
      key :assertion_id
    end
  end

  def self.create!(graph: Graph)
    connection = Database.lease_connection
    graph.storage.create!
    Pglpg::Knowledge::PostgresAssertions.create_table!(connection, table: Row.table_name, nodes_table: graph.nodes_table)
    connection.create_table(Event.table_name) do |t|
      t.string :action, :actor_id, :assertion_id, null: false
    end
  end

  # A host keeps the immutable source-to-node mapping and grants. The example
  # uses a single project and a small in-memory directory of scorecards.
  class Host
    attr_reader :sources, :redirects

    def initialize(projection: Pglpg::Knowledge::KeyedEdges.new, questions: self)
      @questions = questions
      @projection = projection
      @sources = {}
      @redirects = {}
    end

    def bind(context)
      resolve = ->(assertion:, **) { redirects.fetch(assertion.claim, assertion.claim) }
      store = Pglpg::Knowledge::PostgresAssertions.new(model: Row, redirects: resolve, projection: @projection) do |source:, **|
        attrs = { level: source.level }
        { claim: attrs, links: attrs, assertion: attrs }
      end
      host = Pglpg::Knowledge::Host.new(actors: self, projects: self, permissions: self, sources: self,
                                        materials: self, transactions: self, audit: self, questions: @questions,
                                        assertions: store)
      TournamentExample::Review.for(context, project: :league, host:)
    end

    def project?(context:, project:) = project == :league && context.viewer.level.positive?
    def record?(context:, project:, source:, **) = project?(context:, project:) && source.level <= context.viewer.level
    def record_observation?(...) = record?(...)
    def current_id(context:, **) = context.viewer.id
    def identity_domain(**) = "league"

    def allowed_ids(context:, project:, kind:, ids:)
      return [] unless project?(context:, project:)
      return ids if kind == :assertions
      return [] unless kind == :sources

      ids.select { |id| sources[id] && sources[id].level <= context.viewer.level }
    end

    def fetch_many(context:, project:, ids:)
      sources.slice(*allowed_ids(context:, project:, kind: :sources, ids:))
    end

    def transaction(**, &block) = Database.transaction(&block)

    def append(context:, event:, **)
      Event.create!(actor_id: context.viewer.id, assertion_id: event.fetch(:assertion_id).to_s, action: event.fetch(:action))
    end

    def fetch(**) = raise(NotImplementedError, "the example has no question queue")
  end

  def self.run(url)
    Database.establish_connection(url)
    Database.transaction do
      create!
      context = Graph.for(viewer: Viewer.new("scorer", 2, true))
      host = Host.new
      knowledge = host.bind(context)
      match = context.insert_node(:Match)
      team = context.insert_node(:Concept)
      records = [5, 5, 3].each_with_index.map do |value, i|
        revision = "card-#{i + 1}"
        host.sources[revision] = Source.new(context.insert_node(:SourceRevision), 1)
        statement = TournamentExample::Vocabulary.build(subject: match, property: :injury_count, value:,
                                                          qualifiers: { team:, period: "first half" })
        knowledge.record(statement:, source_revision: revision, fields: %w[team period count],
                         mapping: "team-count/v1", activity: "import-1", extractor: "scorecard/v1")
      end
      raise "canonical reuse failed" unless records.map(&:claim).uniq.size == 2 && Row.count == 3
      raise "provenance mismatch" unless records.all? { |record| knowledge.assertion(record.assertion_id) == record }

      puts "Three source assertions, two canonical statements"
      raise ActiveRecord::Rollback
    end
  ensure
    Database.remove_connection
  end
end

RecordingExample.run(ENV.fetch("PGLPG_KNOWLEDGE_DATABASE_URL")) if $PROGRAM_NAME == __FILE__
