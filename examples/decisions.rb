# frozen_string_literal: true

require_relative "citations"

module DecisionExample
  Knowledge = Pglpg::Knowledge
  Database = CitationExample::Database
  Graph = CitationExample::Graph

  class Resolution < Database
    self.table_name = "library_resolutions"
  end

  class Considered < Database
    self.table_name = "library_considered"
  end

  class Selection < Database
    self.table_name = "library_selections"
  end

  def self.create!(graph: Graph)
    CitationExample.create!(graph:)
    Knowledge::PostgresResolutions.create_tables!(
      Database.lease_connection, resolutions: Resolution.table_name, considered: Considered.table_name,
      selections: Selection.table_name, questions: CitationExample::Question.table_name,
      assertions: CitationExample::Assertion.table_name, citations: CitationExample::Attribution.table_name,
      nodes_table: graph.nodes_table
    )
  end

  class Actors
    def initialize
      @agents = {}
    end

    def register(context)
      @agents[context.viewer.id] ||= CitationExample::Source.new(context.insert_node(:Agent), 1)
    end

    def current_id(context:, **) = context.viewer.id

    def fetch_many(context:, project:, ids:)
      CitationExample::Directory.new(@agents).fetch_many(context:, project:, ids:)
    end
  end

  class Library < CitationExample::Library
    attr_reader :actors
    attr_accessor :revision

    def initialize
      super
      @actors = Actors.new
      # Use a stable private key shared by the host processes in a real app.
      @secret = SecureRandom.random_bytes(32)
      @revision = 1
    end

    def bind(context, dispute_reason: false, **options)
      store = Knowledge::PostgresResolutions.new(
        resolutions: Resolution, considered: Considered, selections: Selection,
        secret: @secret, revision: ->(**) { revision }, dispute_reason:
      ) do |context:, question:, citations:, **|
        levels = question.candidates.map { |c| context.find(c.claim).attrs.fetch(:level) }
        levels.concat(citations.map { |c| context.find(c.ref).attrs.fetch(:level) })
        attrs = { level: levels.max }
        { question: { level: 1 }, node: attrs, links: attrs }
      end
      super(context, **options, actors:, resolutions: store)
    end

    def allowed_ids(context:, project:, kind:, ids:)
      return [] unless project?(context:, project:)
      return ids if %i[actors resolutions].include?(kind)

      super
    end

    def resolve?(context:, **) = context.viewer.writer && context.viewer.id != "processor"
    def rebuild_resolutions?(context:, **) = context.viewer.writer && context.viewer.id == "curator"

    def append(context:, event:, **)
      return super unless event.key?(:question_id)

      key = event[:resolution_id] || event[:question_id]
      CitationExample::Event.create!(actor_id: context.viewer.id, action: event.fetch(:action), record_id: key.to_s)
    end
  end

  def self.run(url)
    Database.establish_connection(url)
    Database.transaction do
      create!
      context = Graph.for(viewer: ReferenceExample::Viewer.new("curator", 2, true))
      library = Library.new
      library.actors.register(context)
      session = library.bind(context)
      book = library.register(context, id: "inventory-v1", source: context.insert_node(:Document),
                              kind: :file, blob_id: "scan-1")
      art = context.insert_node(:Artwork)
      first = CitationExample.report(context, library, session, art, "card-a", material: book)
      passage = session.locate(material: book, selector: Knowledge::Selector.page(12))
      id = session.questions.to_a.first.id
      support = session.cite(question_id: id, claim: first.claim, reference_id: passage.id,
                             supplied_by: first.assertion_id, stance: :supports)
      acceptance = session.resolve(question_id: id, token: session.review(id).token, action: :accept,
                                   claims: [first.claim], citation_ids: [support.id])
      CitationExample.report(context, library, session, art, "card-b")
      reopened = session.review(id)
      raise "expected fresh disagreement" unless reopened.question.pending? && reopened.effective == acceptance

      session.resolve(question_id: id, token: reopened.token, action: :request_evidence, reason: "Find the signed loan form")
      raise "lost the standing answer" unless session.review(id).effective == acceptance

      puts "Accepted gallery retained after new disagreement and evidence request"
      raise ActiveRecord::Rollback
    end
  ensure
    Database.remove_connection
  end
end

DecisionExample.run(ENV.fetch("PGLPG_KNOWLEDGE_DATABASE_URL")) if $PROGRAM_NAME == __FILE__
