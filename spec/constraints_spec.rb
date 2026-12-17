# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe "Constraints without a host" do
  let(:vocabulary) do
    Pglpg::Statements.define do
      property :length do
        subject :Artwork
        datatype :quantity
        unit :cm, conversions: { m: 100 }
        qualifier :edition, :string, scope: :required
        qualifier :scale, :string, scope: false
        qualifier :note, :string, scope: false
      end
    end
  end
  let(:registry) do
    Pglpg::Knowledge.define(vocabulary:) do
      single :length do
        constraint :integer
        constraint :minimum, 0
        constraint :maximum, 200
        constraint :required_qualifier, :scale, on: :publishing
        constraint :allowed_qualifiers, :edition, :scale, on: %i[acceptance publishing]
      end
    end
  end
  let(:attributes) { { subject: CollectionExample::Artwork, property: :length, value: 20, qualifiers: { edition: "A" } } }
  let(:values) { Pglpg::Statements::Values }

  def check(attrs, stage = :ingestion)
    registry.validate(attrs, stage:)
  end

  it "returns immutable violations with location, rule, severity, stage and a translation key" do
    result = check(attributes.merge(value: BigDecimal("-0.5")))
    expect(result).not_to be_valid
    expect(result.errors.map(&:rule)).to eq(%i[integer minimum])
    issue = result.errors.first
    expect(issue.path).to eq(%i[value amount])
    expect(issue.severity).to eq(:error)
    expect(issue.stage).to eq(:ingestion)
    expect(issue.message_key).to eq("pglpg.knowledge.integer")
    expect(issue.path).to be_frozen
    expect(result.violations).to be_frozen
  end

  it "checks both bounds after exact unit conversion" do
    value = values.quantity(min: "-0.001", max: "2.01", unit: :m)
    result = check(attributes.merge(value:))
    expect(result.errors.map { |v| [v.path, v.rule] }).to contain_exactly(
      [%i[value min], :integer], [%i[value min], :minimum], [%i[value max], :maximum]
    )
    expect(check(attributes.merge(value: values.quantity("0.03", unit: :m)))).to be_valid
    [0, 200].each { |n| expect(check(attributes.merge(value: n))).to be_valid }
  end

  it "reports invalid datatypes, subjects and fields before evaluating the policy" do
    expect(check(attributes.merge(value: "20")).errors.first.path).to eq([:value])
    expect(check(attributes.merge(subject: 1)).errors.first.rule).to eq(:invalid_ref)
    expect(check(attributes.except(:value)).errors.first.rule).to eq(:required)
    expect(check(attributes.merge(qualifiers: { missing: "x" })).errors.first.rule).to eq(:unknown_qualifier)
    expect(check(attributes.merge(qualifiers: { edition: 1 })).errors.first.path).to eq(%i[qualifiers edition])
    expect(check(attributes.merge(value: "bad")).statement).to be_nil
  end

  it "keeps missing or unknown scope in review without approving it" do
    [{}, { edition: values.unknown }].each do |qualifiers|
      input = attributes.merge(qualifiers:)
      result = check(input)
      expect(result).to be_valid
      expect(result.warnings.map(&:rule)).to eq([:incomplete_scope])
      expect(vocabulary.scope_key(result.statement)).to be_nil
      %i[acceptance publishing].each do |stage|
        expect(check(result.statement, stage).errors.map(&:rule)).to include(:incomplete_scope)
      end
    end
  end

  it "distinguishes unknown from an explicitly absent value" do
    unknown = attributes.merge(value: values.unknown)
    expect(check(unknown).warnings.map(&:rule)).to eq([:unknown_value])
    expect(check(unknown, :acceptance)).not_to be_valid
    expect(check(attributes.merge(value: values.no_value), :acceptance)).to be_valid
  end

  it "uses separate qualifier policies for ingestion, acceptance and publishing" do
    input = attributes.merge(qualifiers: { edition: "A", note: "Check" })
    expect(check(input)).to be_valid
    expect(check(input, :acceptance).errors.first.path).to eq(%i[qualifiers note])
    expect(check(input, :publishing).errors.map(&:rule)).to contain_exactly(:required_qualifier, :allowed_qualifiers)
    [values.unknown, values.no_value].each do |value|
      result = check(attributes.merge(qualifiers: { edition: "A", scale: value }), :publishing)
      expect(result.errors.first.path).to eq(%i[qualifiers scale])
    end
    expect(check(attributes.merge(qualifiers: { edition: "A", scale: "1:1" }), :publishing)).to be_valid
  end

  it "promotes a warning to a blocking error at the configured stage" do
    review = TournamentExample::Review
    input = TournamentExample.count(23)
    ingestion = review.validate(input, stage: :ingestion)
    expect(ingestion).to be_valid
    expect(ingestion.warnings.map(&:rule)).to eq([:maximum])
    expect(review.validate(input, stage: :acceptance).errors.map(&:rule)).to include(:maximum)
  end

  it "rejects misspelled rules, unsupported arguments, stages, severities and policies" do
    v = vocabulary
    [
      -> { constraint :typo },
      -> { constraint :integer, severity: :maybe },
      -> { constraint :minimum, 0, on: :unknown },
      -> { constraint :minimum, 0, on: [] },
      -> { constraint :maximum, Float::INFINITY },
      -> { constraint :required_qualifier, :typo },
      -> { constraint :allowed_qualifiers, :typo },
      -> { constraint :citation_required, true }
    ].each do |invalid|
      expect { Pglpg::Knowledge.define(vocabulary: v) { single :length, &invalid } }.to raise_error(Pglpg::Knowledge::ConfigurationError)
    end
    expect do
      Pglpg::Knowledge.define(vocabulary: v) { single :length, conflicts: :invalid }
    end.to raise_error(Pglpg::Knowledge::ConfigurationError)
    expect do
      Pglpg::Knowledge.define(vocabulary: CollectionExample::Vocabulary) { single(:curator) { constraint :integer } }
    end.to raise_error(Pglpg::Knowledge::ConfigurationError)
    expect { check(attributes, :typo) }.to raise_error(ArgumentError)
  end
end
