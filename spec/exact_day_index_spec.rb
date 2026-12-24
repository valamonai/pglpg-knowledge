# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Pglpg::Knowledge::ExactDayIndex do
  it "orders verified days by day and ID and returns inclusive range IDs" do
    index = described_class.new(rows: [
      [1, "first", 1, "2024-03-02"],
      [2, "second", 1, "2024-03-01"],
      [3, "third", 1, "2024-03-02"],
      [3, nil, nil, "2025-10-01"]
    ], proven: Set["first", "second", "third"], clearance: 1)

    expect(index.ordered.map(&:first)).to eq([3, 1, 2])
    expect(index.range_ids(Date.new(2024, 3, 2), Date.new(2024, 3, 2))).to eq([3, 1])
    expect(index.needs_verification).to be_empty
  end

  it "defers unresolved acceptance, unproved confirmation, unsupported date encodings and restrictions" do
    index = described_class.new(rows: [
      [1, "proved", 1, "2024-03-02"], [1, "alternative", 1, "2024-03-03"],
      [2, nil, nil, "2024-03-02"],
      [3, "restricted", 3, "2024-03-02"],
      [4, "unknown", 1, Pglpg::Knowledge::PostgresFactCandidates::UNKNOWN_DAY],
      [5, "malformed", 1, "2024-02-31"]
    ], proven: Set["proved", "restricted", "unknown", "malformed"], clearance: 2)

    expect(index.dates).to be_empty
    expect(index.needs_verification).to contain_exactly(1, 2, 3, 4, 5)
  end

  it "preserves a verified date conflict without publishing either date" do
    index = described_class.new(rows: [
      [1, "first", 1, "2024-03-02"], [1, "second", 1, "2024-03-03"],
      [1, "third", 1, "2024-03-02"]
    ], proven: Set["first", "second", "third"], clearance: 2)

    expect(index.proved_ids).to eq(Set[1])
    expect(index.dates).to be_empty
    expect(index.needs_verification).to be_empty
  end
end
