# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe "Choice and comparison policies" do
  let(:tournament) { TournamentExample }
  let(:review) { tournament::Review }
  let(:vocabulary) { tournament::Vocabulary }
  let(:values) { Pglpg::Statements::Values }

  it "preserves five observations as four identities, three groups and one conflicting pair" do
    observations = [
      tournament.count(5), tournament.count(5), tournament.count(3, team: 3),
      tournament.count(7, period: "second half"), tournament.count(4)
    ]
    candidates = observations.uniq { |s| vocabulary.identity_key(s) }
    expect(candidates.size).to eq(4)
    expect(candidates.group_by { |s| vocabulary.scope_key(s) }.size).to eq(3)
    conflicts = candidates.combination(2).select { |a, b| review.compare(a, b) == :conflicting }
    expect(conflicts).to eq([[observations.first, observations.last]])
  end

  it "distinguishes agreement, overlap, disjoint ranges, missing scope and distinct scopes" do
    exact = tournament.count(5)
    expect(review.compare(exact, exact)).to eq(:equivalent)
    expect(review.compare(exact, tournament.count(values.quantity(min: 3)))).to eq(:compatible)
    expect(review.compare(exact, tournament.count(values.quantity(min: 7, max: 9)))).to eq(:conflicting)
    expect(review.compare(exact, tournament.count(2, team: 4))).to eq(:different_scope)
    expect(review.compare(exact, tournament.count(values.unknown))).to eq(:indeterminate)
    incomplete = vocabulary.build(subject: exact.subject, property: :injury_count, value: 1)
    expect(review.compare(exact, incomplete)).to eq(:indeterminate)
  end

  it "allows competing candidates but enforces a single effective selection per scope" do
    registry = Pglpg::Knowledge.define(vocabulary:) { single :injury_count }
    first, second = [1, 2].map { |n| tournament.count(n) }
    expect(registry.validate(second, stage: :ingestion, accepted: [first])).to be_valid
    expect(registry.validate(second, stage: :acceptance, accepted: [])).to be_valid
    expect(registry.validate(first, stage: :acceptance, accepted: [first])).to be_valid
    expect(registry.validate(first, stage: :acceptance, accepted: [tournament.count(2, team: 3)])).to be_valid
    overlap = tournament.count(values.quantity(min: 1))
    [second, overlap].each do |candidate|
      issue = registry.validate(candidate, stage: :acceptance, accepted: [first]).errors.first
      expect([issue.rule, issue.path]).to eq([:single_value, [:accepted, 0]])
    end
  end

  it "allows multiple values unless the policy explicitly treats them as disjoint" do
    first, second = CollectionExample::Curators
    registry = CollectionExample::Review
    expect(registry.compare(first, second)).to eq(:compatible)
    expect(registry.validate(second, stage: :acceptance, accepted: [first])).to be_valid
    stricter = Pglpg::Knowledge.define(vocabulary: registry.vocabulary) { multiple :curator, conflicts: :disjoint }
    expect(stricter.compare(first, second)).to eq(:conflicting)
    expect(stricter.validate(second, stage: :acceptance, accepted: [first]).errors.first.rule).to eq(:conflict)
    none = registry.vocabulary.build(subject: first.subject, property: :curator, value: values.no_value)
    expect(registry.compare(first, none)).to eq(:conflicting)
  end
end
