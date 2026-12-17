# frozen_string_literal: true

require "pglpg/knowledge"

module CollectionExample
  Vocabulary = Pglpg::Statements.define do
    property :stored_at do
      subject :Artwork
      object :Gallery
    end

    property :curator do
      subject :Artwork
      object :Person
    end
  end

  Review = Pglpg::Knowledge.define(vocabulary: Vocabulary) do
    single :stored_at
    multiple :curator
  end

  Graph = Pglpg::Graph.define(:collection) do
    node :Artwork
    node :Gallery
    node :Person
    Vocabulary.declare_on(self)
  end

  Artwork = Graph.ref(:node, 1)
  Location = Vocabulary.build(subject: Artwork, property: :stored_at, value: Graph.ref(:node, 2))
  Curators = [3, 4].map { |id| Vocabulary.build(subject: Artwork, property: :curator, value: Graph.ref(:node, id)) }

  # A read-only host with a single authorized viewer and one visible question.
  # Real hosts apply per-record access policies in their database queries.
  class Catalog
    Row = Data.define(:id, :subject, :state) do
      def pending? = state == :pending
      def conflicting? = false
    end
    Question = Row.new(Pglpg::Knowledge::QuestionId.new("gallery-1"), Artwork, :pending)
    Records = { "card-1" => "Gallery inventory card" }.freeze

    def host
      Pglpg::Knowledge::Host.new(
        actors: self, projects: self, sources: self, materials: self,
        permissions: self, transactions: self, audit: self, questions: self
      )
    end

    def project?(context:, project:) = context.viewer == :curator && project == :collection
    def identity_domain(context:, project:) = "collection"

    def allowed_ids(context:, project:, kind:, ids:)
      return [] unless project?(context:, project:) && kind == :sources

      ids & Records.keys
    end

    def fetch_many(context:, project:, ids:)
      return {} unless project?(context:, project:)

      Records.slice(*ids)
    end

    def fetch(context:, project:, operation:, filters:)
      rows = project?(context:, project:) ? [Question] : []
      rows = rows.select { |q| q.subject == filters[:subject] } if filters.key?(:subject)
      rows = rows.select { |q| q.state == filters[:state] } if filters.key?(:state)
      rows = [] if filters[:property] && filters[:property] != :stored_at
      rows = [] if filters[:project] && filters[:project] != project.to_s
      rows = [] if filters[:conflicting]
      rows = rows.select { |q| "#{q.id} stored_at".include?(filters[:search]) } if filters[:search]
      case operation
      when :summary then Pglpg::Knowledge::QueueSummary.new(rows.size, rows.count(&:pending?), 0)
      when :count then rows.size
      when :find then rows.find { |row| row.id == filters.fetch(:id) }
      when :ids then rows.drop((filters.fetch(:page) - 1) * filters.fetch(:per)).take(filters.fetch(:per)).map(&:id)
      when :list then rows.drop((filters.fetch(:page) - 1) * filters.fetch(:per)).take(filters.fetch(:per))
      else raise ArgumentError, "unsupported operation"
      end
    end

    def transaction(context:, project:) = raise(Pglpg::Knowledge::AccessDenied)
    def append(context:, project:, event:) = raise(Pglpg::Knowledge::AccessDenied)
  end

  def self.session
    Review.for(Graph.for(viewer: :curator), project: :collection, host: Catalog.new.host)
  end
end

if $PROGRAM_NAME == __FILE__
  review = CollectionExample.session
  pending = review.questions.pending.for_subject(CollectionExample::Artwork)
  puts "Pending questions: #{pending.count}"
  puts "Question: #{pending.page(1).per(25).to_a.first.id}"
  puts "Visible source: #{review.sources(%w[card-1 card-2]).fetch('card-1')}"
  puts "Curator policy: #{CollectionExample::Review.rule(:curator).cardinality}"
end
