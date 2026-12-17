# frozen_string_literal: true

require_relative "decisions"

module ProvenanceExample
  Database = DecisionExample::Database
  Graph = DecisionExample::Graph
  Knowledge = Pglpg::Knowledge

  class Library < DecisionExample::Library
    attr_reader :profiles, :dependencies

    def initialize
      super
      @profiles = {}
      @dependencies = Set.new
    end

    def bind(context, **options)
      provenance = Knowledge::SourceProvenance.new(dimensions: %i[authenticity reliability]) do |materials:, **|
        profiles.slice(*materials.map(&:id))
      end
      super(context, provenance:, **options)
    end

    def allowed_ids(context:, project:, kind:, ids:)
      return super unless kind == :dependencies
      return [] unless project?(context:, project:)

      ids.select { |id| dependencies.include?(id) }
    end

    def link(context, type, version, origin, level: 1)
      edge = context.insert_edge(type, from: version.ref, to: origin.ref, attrs: { level: })
      dependencies << edge
      edge
    end

    def document(context, id, source: context.insert_node(:Document), level: 1, **profile)
      profiles[id] = Knowledge::SourceProfile.new(**profile)
      register(context, id:, source:, level:, kind: :file, blob_id: "scan-#{id}")
    end
  end

  def self.fixture(context, library, session)
    art = context.insert_node(:Artwork)
    gallery = context.insert_node(:Gallery)
    origin = library.document(context, "interview", primary: true, status: :current)
    reports = 5.times.map do |n|
      article = library.document(context, "article-#{n}", publication: true)
      library.link(context, :QUOTES, article, origin)
      report = CitationExample.report(context, library, session, art, "card-#{n}", material: article, gallery:)
      [report, session.locate(material: article, selector: Knowledge::Selector.page(1))]
    end
    id = session.questions.for_subject(art).to_a.fetch(0).id
    claim = reports.first.first.claim
    citations = reports.map do |report, passage|
      session.cite(question_id: id, claim:, supplied_by: report.assertion_id, reference_id: passage.id, stance: :supports)
    end
    [origin, id, claim, citations]
  end

  def self.run(url)
    Database.establish_connection(url)
    Database.transaction do
      DecisionExample.create!
      context = Graph.for(viewer: ReferenceExample::Viewer.new("curator", 2, true))
      library = Library.new
      library.actors.register(context)
      session = library.bind(context)
      origin, id, claim, citations = fixture(context, library, session)
      result = session.provenance_for(question_id: id, claim:)
      raise "unexpected source counts" unless result.counts == Knowledge::SourceCounts.new(5, 5, 1, nil)

      decision = session.resolve(question_id: id, token: session.review(id).token, action: :accept,
                                 claims: [claim], citation_ids: [citations.first.id])
      library.profiles[origin.id] = library.profiles.fetch(origin.id).with(status: :withdrawn)
      library.revision += 1
      impact = session.evidence_impact(origin.id)
      raise "expected a single dependent claim" unless impact.claims == [claim]
      raise "expected five dependent citations" unless impact.citations.size == 5
      raise "expected the original acceptance" unless impact.decisions.one? &&
                                                     impact.decisions.first.effective? &&
                                                     impact.decisions.first.resolution == decision

      puts "Five reports, five publications, one interview, independence unknown"
      puts "Withdrawal affects one standing decision without rewriting it"
      raise ActiveRecord::Rollback
    end
  ensure
    Database.remove_connection
  end
end

ProvenanceExample.run(ENV.fetch("PGLPG_KNOWLEDGE_DATABASE_URL")) if $PROGRAM_NAME == __FILE__
