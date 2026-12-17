# frozen_string_literal: true

require "pglpg/knowledge"

module TournamentExample
  Vocabulary = Pglpg::Statements.define do
    property :played_at do
      subject :Match
      object :Venue
    end
    property :injury_count do
      subject :Match
      datatype :quantity, integer: true, minimum: 0
      unit :player
      qualifier :team, :concept, scope: :required
      qualifier :period, :string, scope: :required
    end
    property :participant do
      subject :Match
      object :Player
    end
  end

  Review = Pglpg::Knowledge.define(vocabulary: Vocabulary) do
    single :played_at
    single :injury_count
    multiple :participant
  end

  Graph = Pglpg::Graph.define(:tournament) do
    node :Match
    node :Venue
    node :Concept
    node :Player
    node :SourceRevision
    Vocabulary.declare_on(self)

    edge :ASSERTS, from: :SourceRevision, to: :CanonicalStatement do
      property :assertion_id, :integer, required: true
      key :assertion_id
    end
  end

  def self.count(value, team: 2, period: "first half")
    Vocabulary.build(subject: Graph.ref(:node, 1), property: :injury_count, value:,
                     qualifiers: { team: Graph.ref(:node, team), period: })
  end
end

if $PROGRAM_NAME == __FILE__
  vocabulary = TournamentExample::Vocabulary
  observations = [1, 1, 2].map { |n| TournamentExample.count(n) }
  puts "Distinct statements: #{observations.map { |s| vocabulary.identity_key(s) }.uniq.size}"
  puts "Comparable groups: #{observations.map { |s| vocabulary.scope_key(s) }.uniq.size}"
  puts "Different periods: #{vocabulary.compare(observations.first, TournamentExample.count(1, period: 'second half'))}"
end
