# frozen_string_literal: true

require_relative "recording"

module QuestionExample
  class Question < RecordingExample::Database
    self.table_name = "score_questions"
  end

  class Membership < RecordingExample::Database
    self.table_name = "score_memberships"
  end

  class Contribution < RecordingExample::Database
    self.table_name = "score_contributions"
  end

  def self.create!
    Pglpg::Knowledge::PostgresQuestions.create_tables!(
      RecordingExample::Database.lease_connection, questions: Question.table_name,
      memberships: Membership.table_name, contributions: Contribution.table_name,
      assertions: RecordingExample::Row.table_name, nodes_table: RecordingExample::Graph.nodes_table
    )
  end

  class Host < RecordingExample::Host
    attr_reader :retired

    def initialize(resolution: nil, queue: nil, facets: nil)
      @retired = Set.new
      index = Pglpg::Knowledge::PostgresQuestions.new(
        questions: Question, memberships: Membership, contributions: Contribution,
        current: ->(assertion:, **) { !retired.include?(assertion.source_revision) },
        provenance: ->(**args) { provenance(**args) }, resolution:, queue:, facets:
      )
      super(questions: index)
    end

    # Each scorecard in this fixture is a distinct report. No supporting
    # sources or evidence have been attributed to any of its statements.
    def provenance(assertions:, **)
      assertions.to_h do |assertion|
        [assertion.assertion_id, Pglpg::Knowledge::Provenance.new(assertion.source_revision, [], [])]
      end
    end
  end

  def self.run(url)
    db = RecordingExample::Database
    db.establish_connection(url)
    db.transaction do
      RecordingExample.create!
      create!
      context = RecordingExample::Graph.for(viewer: RecordingExample::Viewer.new("scorer", 2, true))
      host = Host.new
      session = host.bind(context)
      match = context.insert_node(:Match)
      home, away = Array.new(2) { context.insert_node(:Concept) }
      observations = [[5, home, "first"], [5, home, "first"], [3, away, "first"],
                      [7, home, "second"], [4, home, "first"]]
      observations.each_with_index do |(value, team, period), i|
        key = "card-#{i + 1}"
        host.sources[key] = RecordingExample::Source.new(context.insert_node(:SourceRevision), 1)
        statement = TournamentExample::Vocabulary.build(subject: match, property: :injury_count, value:,
                                                          qualifiers: { team:, period: })
        session.record(statement:, source_revision: key, fields: %w[team period count],
                       mapping: "team-count/v1", activity: "import-1", extractor: "scorecard/v1")
      end

      questions = session.questions.pending.for_subject(match).to_a
      totals = [questions.sum { |q| q.counts.reports }, questions.sum { |q| q.candidates.size },
                questions.size, questions.sum { |q| q.conflicts.size }]
      raise "unexpected question counts" unless totals == [5, 4, 3, 1]

      puts "Five reports, four claims, three questions, one conflict"
      raise ActiveRecord::Rollback
    end
  ensure
    db.remove_connection
  end
end

QuestionExample.run(ENV.fetch("PGLPG_KNOWLEDGE_DATABASE_URL")) if $PROGRAM_NAME == __FILE__
