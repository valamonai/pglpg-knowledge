# frozen_string_literal: true

require_relative "references"

module CitationExample
  Database = ReferenceExample::Database
  Graph = ReferenceExample::Graph
  Knowledge = Pglpg::Knowledge

  class Assertion < Database
    self.table_name = "library_assertions"
  end

  class Question < Database
    self.table_name = "library_questions"
  end

  class Membership < Database
    self.table_name = "library_memberships"
  end

  class Contribution < Database
    self.table_name = "library_contributions"
  end

  class Attribution < Database
    self.table_name = "library_attributions"
  end

  class Event < Database
    self.table_name = "library_history"
  end

  Review = Knowledge.define(vocabulary: CollectionExample::Vocabulary) do
    single :stored_at do
      constraint :citation_required, on: %i[acceptance publishing]
    end
  end

  def self.create!(graph: Graph)
    ReferenceExample.create!(graph:)
    db = Database.lease_connection
    Knowledge::PostgresAssertions.create_table!(db, table: Assertion.table_name, nodes_table: graph.nodes_table)
    Knowledge::PostgresQuestions.create_tables!(
      db, questions: Question.table_name, memberships: Membership.table_name, contributions: Contribution.table_name,
      assertions: Assertion.table_name, nodes_table: graph.nodes_table
    )
    Knowledge::PostgresCitations.create_table!(
      db, table: Attribution.table_name, questions: Question.table_name, assertions: Assertion.table_name,
      references: ReferenceExample::Passage.table_name, nodes_table: graph.nodes_table
    )
    db.create_table(Event.table_name) do |t|
      t.string :actor_id, :action, :record_id, null: false
    end
  end

  Source = Data.define(:ref, :level)
  Directory = Data.define(:records) do
    def fetch_many(context:, project:, ids:)
      records.slice(*ids).select { |_, source| project == :collection && source.level <= context.viewer.level }
    end
  end

  class Library < ReferenceExample::Library
    attr_reader :sources, :retired

    def initialize
      super
      @sources = {}
      @retired = Set.new
    end

    def source_directory = Directory.new(sources)

    def bind(context, project: :collection, suggestions: false, resolutions: nil, provenance: nil, queue: nil, facets: nil, actors: self, registry: Review)
      assertions = Knowledge::PostgresAssertions.new(model: Assertion) do |source:, **|
        attrs = { level: source.level }
        { claim: attrs, links: attrs, assertion: attrs }
      end
      questions = Knowledge::PostgresQuestions.new(
        questions: Question, memberships: Membership, contributions: Contribution, queue:, facets:,
        current: ->(assertion:, **) { !retired.include?(assertion.source_revision) },
        provenance: method(:report_provenance)
      )
      citations = Knowledge::PostgresCitations.new(model: Attribution, suggestions:) do |context:, reference:, candidate:, assertion:, **|
        level = [levels.fetch(reference.material.id), sources.fetch(assertion.source_revision).level,
                 context.find(candidate.claim).attrs.fetch(:level)].max
        { node: { level: }, links: { level: } }
      end
      host = Knowledge::Host.new(actors:, projects: self, permissions: self, sources: source_directory,
                                 materials: self, transactions: self, audit: self, questions:, assertions:,
                                 references: reference_store, citations:, resolutions:, provenance:)
      registry.for(context, project:, host:)
    end

    def report_provenance(assertions:, **)
      assertions.to_h { |item| [item.assertion_id, Knowledge::Provenance.new(item.source_revision, [], [])] }
    end

    def allowed_ids(context:, project:, kind:, ids:)
      return [] unless project?(context:, project:)
      return ids if %i[assertions citations citation_suggestions].include?(kind)
      return source_directory.fetch_many(context:, project:, ids:).keys if kind == :sources

      super
    end

    def record?(context:, **) = context.viewer.writer && context.viewer.id != "processor"
    def cite?(context:, **) = context.viewer.writer && context.viewer.id != "processor"
    def suggest_citation?(context:, **) = context.viewer.writer && context.viewer.id == "processor"
    def current_id(context:, **) = context.viewer.id

    def append(context:, event:, **)
      key = event.fetch(:action)
      id = event.fetch(:citation_id) { event.fetch(:assertion_id) { event.fetch(:reference_id) } }
      Event.create!(actor_id: context.viewer.id, action: key, record_id: id.to_s)
    end
  end

  def self.report(context, library, session, artwork, revision, material: nil, level: 1, gallery: nil)
    source = context.insert_node(:SourceRevision, attrs: { level: })
    library.sources[revision] = Source.new(source, level)
    context.insert_edge(:PROVIDES, from: source, to: material.ref, attrs: { level: }) if material
    statement = { subject: artwork, property: :stored_at, value: gallery || context.insert_node(:Gallery) }
    session.record(statement:, source_revision: revision, fields: %w[gallery], mapping: "location/v1",
                   activity: "import", extractor: "inventory/v1")
  end

  def self.run(url)
    Database.establish_connection(url)
    Database.transaction do
      create!
      context = Graph.for(viewer: ReferenceExample::Viewer.new("curator", 2, true))
      directory = Library.new
      session = directory.bind(context)
      book = directory.register(context, id: "inventory-v1", source: context.insert_node(:Document),
                                kind: :file, blob_id: "scan-1")
      art = context.insert_node(:Artwork)
      first = report(context, directory, session, art, "card-a", material: book)
      second = report(context, directory, session, art, "card-b")
      passage = session.locate(material: book, selector: Knowledge::Selector.paragraph(2, page: 17))
      input = { question_id: session.questions.to_a.fetch(0).id, reference_id: passage.id,
                supplied_by: first.assertion_id }
      support = session.cite(**input, claim: first.claim, stance: :supports)
      opposite = session.cite(**input, claim: second.claim, stance: :contradicts)
      raise "missing support" unless session.validate(first.statement, stage: :acceptance, citation_ids: [support.id]).valid?
      raise "unexpected support" if session.validate(second.statement, stage: :acceptance, citation_ids: [opposite.id]).valid?

      puts "One passage, two claims, one supporting citation and one contradiction"
      raise ActiveRecord::Rollback
    end
  ensure
    Database.remove_connection
  end
end

CitationExample.run(ENV.fetch("PGLPG_KNOWLEDGE_DATABASE_URL")) if $PROGRAM_NAME == __FILE__
