# frozen_string_literal: true

require "spec_helper"

RSpec.describe Pglpg::Knowledge::VersionAvailability do
  let(:revision) { "committed-1" }
  let(:scope) { { audience: "reader-1", revision: } }
  let(:changes) { { generation: 1 } }
  let(:calls) { [] }
  let(:lookup) do
    lambda do |ids, audience:, revision:|
      calls << [ids, audience, revision]
      ids - ["missing"]
    end
  end
  let(:generation) { ->(**) { changes.fetch(:generation) } }
  let(:pinned) { described_class::VersionSet.new(%w[a b]) }

  it "deduplicates versions and bounds host calls" do
    verifier = described_class.new(lookup:, batch_size: 2)
    proof = verifier.verify(%w[a b b missing c a], **scope)

    expect(calls).to eq([[%w[a b], "reader-1", revision], [%w[missing c], "reader-1", revision]])
    expect(proof.available_versions).to eq(Set.new(%w[a b c]))
    expect(proof).not_to be_reusable
    expect(proof.available_versions).to be_frozen
  end

  it "checks live again when external loss can happen outside the journal" do
    versions = ["present"]
    verifier = described_class.new(lookup: ->(ids, **) { ids & versions })
    first = verifier.verify(["present"], **scope)
    versions.clear

    expect(first.available?("present")).to be(true)
    expect(verifier.verify(["present"], **scope, previous: first).available?("present")).to be(false)
  end

  it "reuses a complete result only for the same verifier, audience, revision, versions and generation" do
    verifier = described_class.new(lookup:, generation:)
    first = verifier.verify(pinned, **scope)

    expect(verifier.verify(pinned, **scope, previous: first)).to equal(first)
    expect(calls.size).to eq(1)
    verifier.verify(pinned, **scope.merge(audience: "reader-2"), previous: first)
    verifier.verify(pinned, **scope.merge(revision: "committed-2"), previous: first)
    verifier.verify(described_class::VersionSet.new(%w[a b]), **scope, previous: first)
    described_class.new(lookup:, generation:).verify(pinned, **scope, previous: first)
    changes[:generation] += 1
    verifier.verify(pinned, **scope, previous: first)
    expect(calls.size).to eq(6)
  end

  it "withholds malformed or unavailable batches without reusing a partial result" do
    fallback = lambda do |ids, **|
      raise described_class::Unavailable if ids == ["unavailable"]

      ids == ["malformed"] ? ["unexpected"] : ids
    end
    verifier = described_class.new(lookup: fallback, generation:, batch_size: 1)
    proof = verifier.verify(described_class::VersionSet.new(%w[a unavailable malformed]), **scope)

    expect(proof.available_versions).to eq(Set["a"])
    expect(proof).not_to be_reusable
  end

  it "checks live when the generation source is unavailable" do
    verifier = described_class.new(lookup:, generation:)
    first = verifier.verify(pinned, **scope)
    changes[:generation] = nil

    second = verifier.verify(pinned, **scope, previous: first)
    expect(calls.size).to eq(2)
    expect(second.available?("a")).to be(true)
    expect(second).not_to be_reusable
  end

  it "withholds positives when a concurrent change invalidates a verification" do
    started = Queue.new
    resume = Queue.new
    verifier = described_class.new(generation:, lookup: lambda do |ids, **|
      started << true
      resume.pop
      ids
    end)
    worker = Thread.new { verifier.verify(["a"], **scope) }
    started.pop
    changes[:generation] += 1
    resume << true

    expect(worker.value.available_versions).to be_empty
    expect(worker.value).not_to be_reusable
  end

  it "recovers after a rollback without reusing a provisional result" do
    verifier = described_class.new(lookup:, generation:)
    committed = verifier.verify(pinned, **scope)
    changes[:generation] = nil
    provisional = verifier.verify(pinned, **scope.merge(revision: "open-transaction"), previous: committed)
    changes[:generation] = 1

    expect(provisional).not_to be_reusable
    expect(verifier.verify(pinned, **scope, previous: provisional).available?("a")).to be(true)
    expect(calls.size).to eq(3)
  end
end
