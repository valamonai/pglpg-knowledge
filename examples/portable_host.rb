# frozen_string_literal: true

require_relative "decisions"

# Shared PostgreSQL plumbing for two applications. The application supplies
# the vocabulary, decision policy, project, user roles and source keys.
module PortableHost
  Database = DecisionExample::Database
  Knowledge = Pglpg::Knowledge
  Viewer = Data.define(:id, :level, :writer, :project)
  Support = Data.define(:question_id, :claim, :citation_id, :assertion_id)

  class Entry < Database
    self.table_name = "portable_queue"
  end

  def self.graph(name, vocabulary, *labels)
    Pglpg::Graph.define(name, connection_class: Database, visibility: ReferenceExample::Policy,
                       write_policy: ReferenceExample::Policy,
                       trusted_writer_allowed: ->(ctx) { ctx.viewer.writer }) do
      column :level, :integer, null: false, default: 1
      labels.each { |label| node label }
      vocabulary.declare_on(self)
      instance_exec(&ReferenceExample::EvidenceSchema)
    end
  end

  def self.run(url, graph)
    Database.establish_connection(url)
    Database.transaction do
      DecisionExample.create!(graph:)
      Knowledge::PostgresQueue.create_table!(Database.lease_connection, table: Entry.table_name,
                                            questions: CitationExample::Question.table_name)
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    Database.remove_connection
  end

  class Directory
    def initialize(project, entries = {})
      @project = project
      @entries = entries
    end

    def fetch_many(context:, project:, ids:)
      return {} unless context.viewer.project == project && @project == project

      @entries.slice(*ids).select { |_, entry| entry.level <= context.viewer.level }
    end
  end

  class Actors < Directory
    def register(context)
      @entries[context.viewer.id] ||= CitationExample::Source.new(context.insert_node(:Agent), 1)
    end

    def current_id(context:, **) = context.viewer.id
  end

  class Workspace < DecisionExample::Library
    attr_reader :context, :session

    def initialize(graph, registry, viewer)
      super()
      @project = viewer.project
      @registry = registry
      @actors = Actors.new(@project)
      @context = graph.for(viewer:)
      @actors.register(context)
      @session = open_for(viewer)
    end

    def project?(context:, project:) = project == @project && context.viewer.project == project && context.viewer.level.positive?
    def identity_domain(**) = @project.to_s
    def source_directory = Directory.new(@project, sources)
    def refresh_queue?(context:, **) = context.viewer.writer
    def rebuild_resolutions?(context:, **) = context.viewer.writer && reviewer?(context.viewer.id)
    def resolve?(context:, **) = context.viewer.writer && reviewer?(context.viewer.id)

    def open_for(viewer, indexed: true)
      audience = ->(context:, **) { JSON.generate([context.viewer.to_h, revision]) }
      queue = Knowledge::PostgresQueue.new(entries: Entry, audience:) if indexed
      bind(context.graph.for(viewer:), project: @project, registry: @registry, queue:)
    end

    # A submission and a versioned scan are separate inputs. Attribute one
    # specific passage to the exact canonical claim before selecting support.
    def submit(key, statement, page:, level: 1)
      raise ArgumentError, "use a new source revision" if sources.key?(key)

      source = context.insert_node(:SourceRevision, attrs: { level: })
      sources[key] = CitationExample::Source.new(source, level)
      item = session.record(statement:, source_revision: key, fields: [statement.fetch(:property).to_s],
                            mapping: "#{@project}/v1", activity: "import", extractor: "table/v1")
      file = register(context, id: "scan-#{key}", source: context.insert_node(:Document, attrs: { level: }),
                      level:, kind: :file, blob_id: "blob-#{key}")
      context.insert_edge(:PROVIDES, from: source, to: file.ref, attrs: { level: })
      passage = session.locate(material: file, selector: Knowledge::Selector.page(page))
      views = session.views(subject: item.statement.subject, property: item.statement.property)
      id = views.candidates.find { |candidate| candidate.claim == item.claim }.question_id
      link = session.cite(question_id: id, claim: item.claim, reference_id: passage.id,
                          supplied_by: item.assertion_id, stance: :supports)
      Support.new(id, item.claim, link.id, item.assertion_id)
    end

    def select(*items, action: :accept, reason: nil)
      id = items.map(&:question_id).uniq.sole
      session.resolve(question_id: id, token: session.review(id).token, action:, reason:,
                      claims: items.map(&:claim).uniq, citation_ids: items.map(&:citation_id))
    end

    def verify_queue
      live = open_for(context.viewer, indexed: false)
      session.refresh_queue!
      raise "index missing" unless Entry.exists?
      raise "wrong summary" unless session.questions.summary == live.questions.summary
      raise "wrong page" unless session.questions.page(1).per(25).ids == live.questions.page(1).per(25).ids
      raise "wrong pending IDs" unless session.questions.pending.ids == live.questions.pending.ids
    end
  end
end
