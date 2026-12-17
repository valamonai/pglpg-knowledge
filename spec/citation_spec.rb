# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe "Candidate-specific evidence" do
  include_context "collection"
  let(:statement) { TournamentExample.count(3) }
  let(:review) { TournamentExample::Review }
  let(:viewer) { TournamentExample::Graph.for(viewer: :curator) }
  let(:citations) { double("citation adapter", fetch_many: {}) }
  let(:bound) { review.for(viewer, project: :collection, host: host.with(citations:)) }
  let(:key) { bound.keys(statement).statement }
  let(:link) { Pglpg::Knowledge::CitationLink.new(key, :supports) }

  def accept(ids, input = statement)
    bound.validate(input, stage: :acceptance, citation_ids: ids)
  end

  it "fails closed without a host, adapter or authorized citation" do
    expect(review.validate(statement, stage: :acceptance).errors.map(&:rule)).to eq([:citation_required])
    without = review.for(viewer, project: :collection, host:)
    expect(without.validate(statement, stage: :acceptance, citation_ids: [1])).not_to be_valid
    expect(citations).not_to receive(:fetch_many)
    expect(accept([])).not_to be_valid
    expect(accept([1])).not_to be_valid
    expect(bound.validate(statement, stage: :ingestion, citation_ids: [1])).to be_valid
  end

  it "checks the selected and permitted subset in a single batch" do
    scope = { context: viewer, project: :collection }
    expect(catalog).to receive(:allowed_ids).with(**scope, kind: :citations, ids: [1, 2, 3]).once.and_return([1, 3])
    expect(citations).to receive(:fetch_many).with(**scope, ids: [1, 3]).once.and_return(1 => link)
    expect(accept([1, 2, 1, 3])).to be_valid
  end

  it "ignores unselected, unauthorized, contradictory and missing links" do
    allow(catalog).to receive(:allowed_ids).and_return([1])
    allow(citations).to receive(:fetch_many).and_return({ 2 => link, 4 => link }, { 1 => link.with(stance: :contradicts) }, {})
    3.times { expect(accept([1, 2]).errors.map(&:rule)).to eq([:citation_required]) }
  end

  it "checks the full canonical identity, including domain, scope, qualifiers and value" do
    allow(catalog).to receive(:allowed_ids).and_return([1])
    allow(citations).to receive(:fetch_many).and_return(1 => link)
    expect(accept([1], TournamentExample.count(1))).not_to be_valid
    expect(accept([1], TournamentExample.count(3, team: 4))).not_to be_valid
    qualified = review.vocabulary.build(**statement.to_attributes.merge(
      qualifiers: statement.qualifiers + [review.vocabulary.property_value(:scorecard, "A")]
    ))
    expect(accept([1], qualified)).not_to be_valid
    foreign = review.vocabulary.identity_key(statement, domain: "separate")
    [foreign, key.with(canonical: "different")].each do |incorrect|
      allow(citations).to receive(:fetch_many).and_return(1 => link.with(statement_key: incorrect))
      expect(accept([1])).not_to be_valid
    end
  end

  it "rechecks access on each validation and enforces separate publishing requirements" do
    allow(catalog).to receive(:allowed_ids).and_return([1], [1], [])
    allow(citations).to receive(:fetch_many).and_return(1 => link)
    expect(accept([1])).to be_valid
    result = bound.validate(statement, stage: :publishing, citation_ids: [1])
    expect(result.errors.map(&:rule)).to eq([:required_qualifier])
    expect(accept([1])).not_to be_valid
  end
end
