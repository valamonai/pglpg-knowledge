# frozen_string_literal: true

require_relative "questions"

module QueueExample
  Database = RecordingExample::Database
  Graph = RecordingExample::Graph
  Knowledge = Pglpg::Knowledge

  class Entry < Database
    self.table_name = "score_queue"
  end

  def self.create!
    RecordingExample.create!
    QuestionExample.create!
    Knowledge::PostgresQueue.create_table!(Database.lease_connection, table: Entry.table_name,
                                          questions: QuestionExample::Question.table_name)
  end

  class Host < QuestionExample::Host
    attr_accessor :access_revision

    def initialize(indexed: true, resolution: nil, facets: nil)
      @access_revision = 1
      queue = Knowledge::PostgresQueue.new(entries: Entry, audience: method(:audience)) if indexed
      super(queue:, resolution:, facets:)
    end

    def audience(context:, project:)
      # This example grants identical access to viewers of the same level.
      JSON.generate([context.viewer.level, access_revision])
    end

    def refresh_queue?(context:, **) = context.viewer.writer
  end

  def self.run(url)
    Database.establish_connection(url)
    Database.transaction do
      create!
      host = Host.new
      viewer = RecordingExample::Viewer.new("scorer", 2, true)
      context = Graph.for(viewer:)
      session = host.bind(context)
      match = context.insert_node(:Match)
      team = context.insert_node(:Concept)
      [5, 3].each_with_index do |value, i|
        key = "card-#{i}"
        host.sources[key] = RecordingExample::Source.new(context.insert_node(:SourceRevision), 1)
        statement = TournamentExample::Vocabulary.build(subject: match, property: :injury_count, value:,
                                                         qualifiers: { team:, period: "first half" })
        session.record(statement:, source_revision: key, fields: %w[count], mapping: "team/v1",
                       activity: "import", extractor: "scorecard/v1")
      end
      session.refresh_queue!
      queue = session.questions.pending.for_subject(match)
      item = queue.page(1).per(25).to_a.fetch(0)
      raise "inconsistent detail" unless queue.ids == [item.id] && item == queue.find(item.id)
      raise "inconsistent counts" unless queue.summary.conflicting == 1 && queue.count == 1

      puts "One pending question, two visible candidates, one conflict"
      raise ActiveRecord::Rollback
    end
  ensure
    Database.remove_connection
  end
end

QueueExample.run(ENV.fetch("PGLPG_KNOWLEDGE_DATABASE_URL")) if $PROGRAM_NAME == __FILE__
