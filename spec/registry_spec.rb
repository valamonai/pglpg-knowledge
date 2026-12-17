# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Pglpg::Knowledge do
  include_context "collection"

  it "loads both entry points without Rails or a database" do
    expect(defined?(Rails)).to be_nil
    expect(ActiveRecord::Base.connected?).to be_falsey
    expect(Pglpg::Knowledge::VERSION).to be_a(String)
  end

  it "gets the comparison scope from the versioned property" do
    review = TournamentExample::Review
    rule = review.rule(:injury_count)
    expect(rule.scope).to equal(review.vocabulary.definition_for(:injury_count).scope)
    expect(rule.scope).to eq(team: :required, period: :required)
    expect(rule.cardinality).to eq(:single)
    expect(review.rule(:participant).cardinality).to eq(:multiple)
    expect(review.rule(:played_at).scope).to be_empty
    expect(rule).to be_frozen
    expect(review).to be_frozen
  end

  it "supports different cardinalities for historical definitions" do
    vocabulary = Pglpg::Statements.define do
      property(:caption, version: 1) { subject :Artwork; datatype :string }
      property(:caption, version: 2) { subject :Artwork; datatype :string }
    end
    review = described_class.define(vocabulary:) do
      single :caption, version: 1
      multiple :caption
    end
    expect(review.rule(:caption, version: 1).cardinality).to eq(:single)
    expect(review.rule(:caption).cardinality).to eq(:multiple)
    latest = described_class.define(vocabulary:) { single :caption }
    previous = vocabulary.build(subject: artwork, property: :caption, definition_version: 1, value: "View")
    bound = latest.for(context, project: :collection, host:)
    expect { bound.keys(previous) }.to raise_error(Pglpg::Knowledge::ConfigurationError)
  end

  it "rejects an invalid vocabulary and empty or duplicate declarations" do
    vocabulary = CollectionExample::Vocabulary
    expect { described_class.define(vocabulary: nil) {} }.to raise_error(Pglpg::Knowledge::ConfigurationError)
    expect { described_class.define(vocabulary:) {} }.to raise_error(Pglpg::Knowledge::ConfigurationError)
    expect do
      described_class.define(vocabulary:) { single :stored_at; multiple :stored_at }
    end.to raise_error(Pglpg::Knowledge::ConfigurationError)
  end

  it "rejects unknown properties and versions" do
    vocabulary = CollectionExample::Vocabulary
    expect { described_class.define(vocabulary:) { single :unknown } }.to raise_error(Pglpg::Statements::ValidationError)
    expect { described_class.define(vocabulary:) { single :curator, version: 9 } }.to raise_error(Pglpg::Statements::ValidationError)
  end

  it "keeps distinct participant identities in the same scope" do
    first, second = CollectionExample::Curators.map { |s| session.keys(s) }
    expect(first.statement).not_to eq(second.statement)
    expect(first.scope).to eq(second.scope)
    expect(first.scope).not_to be_nil
  end

  it "separates identity domains even for identical statements" do
    statement = CollectionExample::Location
    first = session.keys(statement)
    allow(catalog).to receive(:identity_domain).and_return("another")
    second = CollectionExample::Review.for(context, project: :collection, host:).keys(statement)
    expect(first.statement).not_to eq(second.statement)
    expect(first.scope).not_to eq(second.scope)
  end

  it "refuses cross-graph references" do
    foreign = CollectionExample::Vocabulary.build(subject: TournamentExample::Graph.ref(:node, 1),
                                                 property: :curator, value: TournamentExample::Graph.ref(:node, 2))
    expect { session.keys(foreign) }.to raise_error(Pglpg::Statements::ValidationError)
  end

  it "supports direct assertions targeting canonical scalar and entity nodes" do
    type = TournamentExample::Graph.type
    edge = type.edge_type!(:ASSERTS)
    expect(edge.key.properties).to eq([:assertion_id])
    expect(type.node_types_with_label(edge.to).map(&:name)).to include(:CanonicalScalarStatement, :CanonicalEntityStatement_Venue)
    expect(type.node_type!(:ScalarStatement).label?(edge.to)).to be(false)
  end

  it "keeps incomplete scopes separate from fully specified observations" do
    example = TournamentExample
    review = example::Review.for(example::Graph.for(viewer: :curator), project: :collection, host:)
    keys = [1, 1, 2].map { |n| review.keys(example.count(n)) }
    expect(keys.map(&:statement).uniq.size).to eq(2)
    expect(keys.map(&:scope).uniq.size).to eq(1)
    expect(keys.first.scope).not_to eq(review.keys(example.count(1, team: 3)).scope)
    expect(keys.first.scope).not_to eq(review.keys(example.count(1, period: "second half")).scope)
    incomplete = example::Vocabulary.build(subject: example::Graph.ref(:node, 1), property: :injury_count, value: 1)
    expect(review.keys(incomplete).scope).to be_nil
  end

  it "gives opaque assertion and question IDs distinct identities" do
    mutable = +"abc"
    id = Pglpg::Knowledge::AssertionId.new(mutable)
    mutable.clear
    expect(id.to_s).to eq("abc")
    expect(id.value).to be_frozen
    expect(id).not_to eq(Pglpg::Knowledge::QuestionId.new("abc"))
    expect(Pglpg::Knowledge::QuestionId.new(5)).to eq(Pglpg::Knowledge::QuestionId.new("5"))
    [nil, 0, " ", artwork].each do |value|
      expect { Pglpg::Knowledge::QuestionId.new(value) }.to raise_error(ArgumentError)
    end
  end
end
