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

  it "takes per-assertion observation provenance and audits each successful import once" do
    records.first.merge!(import_key: "first", stance: :supports, locators: ["page 1", "row 3"])
    records.last.merge!(import_key: "second", stance: :refutes, observed_at: Time.utc(2026, 12, 1))
    first = session.record_many(source_revision: revision, records:)
    expect(first.map(&:stance)).to eq(%i[supports refutes])
    expect(first.map(&:import_key)).to eq(%w[first second])
    expect(session.record_many(source_revision: revision, records:)).to eq(first)
    expect(totals).to eq([2, 2, 2, 2])
  end

  it "returns the same assertion twice for identical observations in a single batch" do
    records.first.merge!(import_key: "first", stance: :supports)
    first, repeated = session.record_many(source_revision: revision, records: [records.first, records.first.dup])
    expect(repeated).to eq(first)
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "rolls back all observations when an appended assertion is hidden" do
    records.first[:import_key] = "first"
    records.last[:import_key] = "second"
    allow(host).to receive(:allowed_ids).and_wrap_original do |authorize, kind:, ids:, **scope|
      granted = authorize.call(kind:, ids:, **scope)
      kind == :assertions ? granted.take(1) : granted
    end
    expect { session.record_many(source_revision: revision, records:) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "rolls back every observation when writing a later audit fails" do
    records.first[:import_key] = "first"
    records.last[:import_key] = "second"
    calls = 0
    allow(host).to receive(:append).and_wrap_original do |append, **args|
      append.call(**args)
      calls += 1
      raise "audit failed" if calls == 2
    end
    expect { session.record_many(source_revision: revision, records:) }.to raise_error("audit failed")
    expect(totals).to eq([0, 0, 0, 0])
  end
end
