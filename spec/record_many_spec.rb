# frozen_string_literal: true

require_relative "spec_helper"
require_relative "support/scorecards"

RSpec.describe "recording several statements from one revision" do
  include_context "scorecards"

  let(:vocabulary) do
    Pglpg::Statements.define do
      property :score do
        subject :Match
        datatype :quantity, integer: true
      end
    end
  end
  let(:rules) { Pglpg::Knowledge.define(vocabulary:) { single :score } }
  let(:session) do
    stub_const("TournamentExample::Review", rules)
    host.bind(context)
  end
  let(:records) do
    [3, 4].map do |value|
      input.except(:source_revision).merge(mapping: "score/#{value}",
        statement: vocabulary.build(property: :score, subject: match_ref, value:))
    end
  end

  it "preserves order, verifies each stored assertion and reuses it on retry" do
    first = session.record_many(source_revision: revision, records:)
    expect(first.map(&:mapping)).to eq(%w[score/3 score/4])
    expect(first.map { |item| session.assertion(item.assertion_id) }).to eq(first)
    expect(session.record_many(source_revision: revision, records:)).to eq(first)
    expect(totals).to eq([2, 2, 2, 2])
  end

  it "rolls back the whole batch on a mapping conflict" do
    records.last[:mapping] = records.first[:mapping]
    expect { session.record_many(source_revision: revision, records:) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "rejects per-item revision overrides and preserves the original records" do
    records.last[:source_revision] = "unrelated"
    expect { session.record_many(source_revision: revision, records:) }.to raise_error(ArgumentError)
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "requires a grant for every mapping" do
    allow(host).to receive(:record?) { |mapping:, **| mapping == "score/3" }
    expect { session.record_many(source_revision: revision, records:) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(totals).to eq([0, 0, 0, 0])
  end
end
