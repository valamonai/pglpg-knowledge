# frozen_string_literal: true

require_relative "decisions"
require_relative "tournament"

module ViewExample
  Database = DecisionExample::Database
  Knowledge = Pglpg::Knowledge
  Policy = ReferenceExample::Policy
  Graph = Pglpg::Graph.define(:fixtures, connection_class: Database, visibility: Policy, write_policy: Policy,
                              trusted_writer_allowed: ->(context) { context.viewer.writer }) do
    column :level, :integer, null: false, default: 1
    node :Match
    node :Venue do
      property :name, :string, required: true
    end
    node :Concept
    node :Player
    TournamentExample::Vocabulary.declare_on(self)
    instance_exec(&ReferenceExample::EvidenceSchema)
  end

  Review = Knowledge.define(vocabulary: TournamentExample::Vocabulary) do
    single :played_at do
      constraint :citation_required, on: :acceptance
    end
    single :injury_count do
      constraint :citation_required, on: :acceptance
    end
    single :attendance
    multiple :participant
  end

  class Fixture
    attr_reader :library, :context, :session, :match, :team

    def initialize
      @library = DecisionExample::Library.new
      @context = Graph.for(viewer: ReferenceExample::Viewer.new("curator", 3, true))
      library.actors.register(context)
      @session = library.bind(context, registry: Review)
      @match = context.insert_node(:Match)
      @team = context.insert_node(:Concept)
    end

    def venue(name) = context.insert_node(:Venue, properties: { name: })

    def report(key, property:, value:, qualifiers: {}, level: 1, **times)
      library.sources[key] ||= CitationExample::Source.new(context.insert_node(:SourceRevision, attrs: { level: }), level)
      session.record(statement: { subject: match, property:, value:, qualifiers: }, source_revision: key,
                     fields: [property.to_s], mapping: "card/v1", activity: "import", extractor: "card/v1", **times)
    end

    def support(item, key, page: 1, claim: item.claim, stance: :supports)
      file = library.register(context, id: key, source: context.insert_node(:Document), kind: :file, blob_id: "scan-#{key}")
      context.insert_edge(:PROVIDES, from: item.source, to: file.ref)
      passage = session.locate(material: file, selector: Knowledge::Selector.page(page))
      views = session.views(subject: match, property: item.statement.property)
      target = views.candidates.find { |candidate| candidate.claim == claim }
      session.cite(question_id: target.question_id, claim:, supplied_by: item.assertion_id, reference_id: passage.id, stance:)
    end

    def accept(citation, action: :accept, reason: nil)
      id = citation.question_id
      session.resolve(question_id: id, token: session.review(id).token, action:, reason:,
                      claims: [citation.claim], citation_ids: [citation.id])
    end
  end

  def self.run(url)
    Database.establish_connection(url)
    Database.transaction(isolation: :repeatable_read) do
      DecisionExample.create!(graph: Graph)
      fixture = Fixture.new
      session = fixture.session
      venues = session.views(subject: fixture.match, property: :played_at)
      card = fixture.report("scorecard", property: :played_at, value: fixture.venue("Cedar Hill"))
      raise "unexpected acceptance" unless venues.candidates.one? && venues.accepted.empty?

      first = fixture.accept(fixture.support(card, "programme-v1", page: 2))
      correction = fixture.report("amendment", property: :played_at, value: fixture.venue("Oak Park"))
      fixture.accept(fixture.support(correction, "programme-v2"), action: :replace, reason: "Venue corrected")
      earlier = venues.accepted(as_of: first.decided_at).fetch(0)
      raise "lost original claim" unless earlier.claim == card.claim
      raise "lost original material" unless earlier.citations.first.reference.material.id == "programme-v1"

      observation = fixture.report("medical-card", property: :injury_count, value: 5,
                                   qualifiers: { team: fixture.team, period: "first half" },
                                   event_at: Time.utc(2026, 2, 1, 14), observed_through: Time.utc(2026, 2, 1, 14, 45))
      fixture.accept(fixture.support(observation, "medical-log"))
      count = session.views(subject: fixture.match, property: :injury_count).accepted.fetch(0)
      raise "lost the scope" unless count.qualifiers == observation.statement.qualifiers

      page = session.accepted_facts(subjects: [fixture.match], property: :played_at, limit: 1)
      raise "wrong venue" unless page.facts == venues.accepted && !page.overflow?
      facts = session.accepted_facts(question_ids: [count.question_id, page.facts.first.question_id]).facts
      raise "wrong order" unless facts == [count, page.facts.first]

      puts "Venue changed from #{fixture.context.find(earlier.value)[:name]} to #{fixture.context.find(venues.accepted.first.value)[:name]}"
      puts "#{count.value.amount.to_i} injured for the selected team in the first half"
      raise ActiveRecord::Rollback
    end
  ensure
    Database.remove_connection
  end
end

ViewExample.run(ENV.fetch("PGLPG_KNOWLEDGE_DATABASE_URL")) if $PROGRAM_NAME == __FILE__
