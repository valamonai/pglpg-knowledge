# frozen_string_literal: true

require_relative "collection"

module ReferenceExample
  class Database < ActiveRecord::Base
    self.abstract_class = true
  end

  class Pin < Database
    self.table_name = "library_pins"
  end

  class Passage < Database
    self.table_name = "library_passages"
  end

  class Event < Database
    self.table_name = "library_events"
  end

  Viewer = Data.define(:id, :level, :writer)
  module Policy
    def self.node(table, viewer) = table[:level].lteq(viewer.level)
    def self.edge(table, viewer) = table[:level].lteq(viewer.level)
    def self.authorize?(request) = request.viewer.writer && request.attrs.fetch(:level, 1) <= request.viewer.level
  end

  EvidenceSchema = proc do
    node :Document
    node :SourceRevision
    Pglpg::Knowledge::PostgresReferences.declare_on(self, source: :Document)
    edge :PROVIDES, from: :SourceRevision, to: :MaterialVersion
    edge :ASSERTS, from: :SourceRevision, to: :CanonicalStatement do
      property :assertion_id, :integer, required: true
      key :assertion_id
    end
    Pglpg::Knowledge::PostgresCitations.declare_on(self)
    node :Agent
    Pglpg::Knowledge::PostgresResolutions.declare_on(self)
    Pglpg::Knowledge::SourceProvenance.declare_on(self)
  end

  Graph = Pglpg::Graph.define(:library, connection_class: Database, visibility: Policy, write_policy: Policy,
                              trusted_writer_allowed: ->(context) { context.viewer.writer }) do
    column :level, :integer, null: false, default: 1
    node :Artwork
    node :Gallery
    node :Person
    CollectionExample::Vocabulary.declare_on(self)
    instance_exec(&EvidenceSchema)
  end

  def self.create!(graph: Graph)
    db = Database.lease_connection
    graph.storage.create!
    Pglpg::Knowledge::PostgresReferences.create_tables!(
      db, pins: Pin.table_name, references: Passage.table_name, nodes_table: graph.nodes_table
    )
    db.create_table(Event.table_name) do |t|
      t.string :actor_id, :action, :reference_id, null: false
    end
  end

  # The host supplies a protected version directory. The example uses memory
  # for the directory and delegates file storage and preview to the caller.
  class Library
    attr_reader :versions, :levels

    def initialize
      @versions = {}
      @levels = {}
    end

    def register(context, id:, source:, level: 1, **attributes)
      ref = context.trusted_writer.insert_node(:MaterialVersion, properties: { version_id: id }, attrs: { level: })
      context.insert_edge(:VERSION_OF, from: ref, to: source, attrs: { level: })
      levels[id] = level
      versions[id] = Pglpg::Knowledge::MaterialVersion.new(id:, ref:, source:, **attributes)
    end

    def reference_store
      Pglpg::Knowledge::PostgresReferences.new(pins: Pin, references: Passage) do |material:, **|
        attrs = { level: levels.fetch(material.id) }
        { node: attrs, edge: attrs }
      end
    end

    def bind(context, project: :collection)
      references = reference_store
      host = Pglpg::Knowledge::Host.new(actors: self, projects: self, permissions: self, sources: self,
                                        materials: self, transactions: self, audit: self, questions: self, references:)
      CollectionExample::Review.for(context, project:, host:)
    end

    def project?(context:, project:) = project == :collection && context.viewer.level.positive?
    def identity_domain(**) = "museum"
    def locate?(context:, project:, **) = project?(context:, project:) && context.viewer.writer

    def allowed_ids(context:, project:, kind:, ids:)
      return [] unless project?(context:, project:)
      return ids if kind == :references
      return [] unless kind == :materials

      ids.select { |id| levels.key?(id) && levels[id] <= context.viewer.level }
    end

    def fetch_many(context:, project:, ids:)
      versions.slice(*allowed_ids(context:, project:, kind: :materials, ids:))
    end

    def transaction(**, &block) = Database.transaction(&block)

    def append(context:, event:, **)
      Event.create!(actor_id: context.viewer.id, action: event.fetch(:action), reference_id: event.fetch(:reference_id).to_s)
    end

    def fetch(**) = raise(NotImplementedError, "the example has no question queue")
  end

  def self.run(url)
    Database.establish_connection(url)
    Database.transaction do
      create!
      context = Graph.for(viewer: Viewer.new("curator", 2, true))
      directory = Library.new
      session = directory.bind(context)
      document = context.insert_node(:Document)
      book = directory.register(context, id: "catalogue-v1", source: document, kind: :file, blob_id: "scan-1")
      revision = context.insert_node(:SourceRevision)
      context.insert_edge(:PROVIDES, from: revision, to: book.ref)
      selector = Pglpg::Knowledge::Selector.paragraph(2, page: 35)
      first = session.locate(material: book, selector:)
      second = session.locate(material: book, selector: Pglpg::Knowledge::Selector.page(42))
      raise "passage reuse failed" unless session.locate(material: book, selector:) == first
      raise "passage lookup failed" unless session.reference(first.id) == first
      raise "unexpected reference count" unless first != second && session.references_for(book.id).size == 2

      puts "One catalogue version, two distinct references, one reused passage"
      raise ActiveRecord::Rollback
    end
  ensure
    Database.remove_connection
  end
end

ReferenceExample.run(ENV.fetch("PGLPG_KNOWLEDGE_DATABASE_URL")) if $PROGRAM_NAME == __FILE__
