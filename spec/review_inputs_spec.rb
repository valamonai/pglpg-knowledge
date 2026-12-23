# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Pglpg::Knowledge::PostgresQuestions::ReviewInputs do
  let(:graph) { Object.new }
  let(:context) { Pglpg::Context.new(graph, :curator) }
  let(:registry) { Object.new }
  let(:row) do
    Struct.new(:id, :subject_id, :property_id, :scope_version, :scope_digest, :scope_canonical)
          .new("question", 1, "venue", 1, "digest", "{}")
  end
  let(:stamp) { 1 }
  let(:version) { ->(_row) { stamp } }
  let(:cache) { described_class.new(&version) }
  let(:batch) { Struct.new(:questions, :rows, :sources) }

  def fetch(current_row = row, current_context = context)
    cache.fetch(current_row, context: current_context, project: :collection, domain: "main", registry:) { yield }
  end

  def verified(question = :question)
    batch.new({ row.id => question }, { row.id => row }, { "assertion" => :source })
  end

  it "reuses verified inputs with the current database row" do
    first = fetch { verified }
    current = row.dup
    reused = fetch(current) { raise "unexpected verification" }

    expect(reused.questions).to equal(first.questions)
    expect(reused.sources).to equal(first.sources)
    expect(reused.rows.fetch(row.id)).to equal(current)
  end

  it "misses for a different viewer or temporal scope" do
    fetch { verified }
    other_viewer = Pglpg::Context.new(graph, :visitor)
    historical_viewer = Pglpg::Context.new(graph, :visitor, as_of: Date.new(2026, 1, 1))

    expect(fetch(row, other_viewer) { verified(:visitor) }.questions.values).to eq([:visitor])
    expect(fetch(row, historical_viewer) { verified(:historical) }.questions.values).to eq([:historical])
  end

  it "drops prior inputs when the stamp is unavailable and eligibility is empty" do
    fetch { verified }
    allow(self).to receive(:stamp).and_return(nil, 1, 1)
    expect(fetch { batch.new({}, { row.id => row }, {}) }.questions).to be_empty
    expect(fetch { verified(:updated) }.questions.values).to eq([:updated])
  end

  it "does not retain inputs when the stamp changes during verification" do
    allow(self).to receive(:stamp).and_return(1, 2, 1, 1)
    fetch { verified }

    expect(fetch { verified(:updated) }.questions.values).to eq([:updated])
  end
end
