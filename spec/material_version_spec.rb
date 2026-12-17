# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Pglpg::Knowledge::MaterialVersion do
  let(:attributes) do
    { id: "edition-7", ref: CollectionExample::Graph.ref(:node, 11), source: CollectionExample::Graph.ref(:node, 10) }
  end
  let(:url) { "https://catalogue.example/collection" }
  let(:retrieved) { Time.new(2024, 2, 15, 14, 30, 0, "+03:00") }

  it "distinguishes a URL, a timed capture and an immutable file" do
    live = described_class.new(**attributes, kind: :live_url, url:)
    capture = described_class.new(**attributes, kind: :capture, url:, sha256: "a" * 64, retrieved_at: retrieved)
    file = described_class.new(**attributes, kind: :file, blob_id: "file-1")
    expect(live).not_to be_pinned
    expect(capture).to be_pinned
    expect(file).to be_pinned
    expect(capture.retrieved_at).to be_utc
    expect(capture.retrieved_at).to be_frozen
    expect(capture.with(retrieved_at: retrieved.getutc, sha256: "A" * 64).fingerprint).to eq(capture.fingerprint)
    expect([live, capture, file, capture.with(retrieved_at: retrieved + 1), file.with(blob_id: "file-2")]
             .map(&:fingerprint).uniq.size).to eq(5)
    expect([capture.inspect, capture.to_s].join).not_to include(url)
  end

  it "owns its inputs even when a caller later changes the strings" do
    id = +"version"
    blob = +"bytes"
    file = described_class.new(**attributes, id:, blob_id: blob, kind: :file)
    id.clear
    blob.clear
    expect([file.id, file.blob_id]).to eq(%w[version bytes])
    expect(file.blob_id).to be_frozen
  end

  it "rejects ambiguous pins, mismatched graph endpoints and unrecognized URL forms" do
    invalid = [
      { kind: :file }, { kind: :file, blob_id: "" }, { kind: :file, sha256: "abc" },
      { kind: :file, blob_id: "one", id: " " }, { kind: :file, blob_id: "one", url: },
      { kind: :capture, url:, retrieved_at: retrieved }, { kind: :capture, url:, blob_id: "one" },
      { kind: :live_url, url:, retrieved_at: retrieved }, { kind: :live_url, url:, sha256: "a" * 64 },
      { kind: :live_url, url: "file:///local" }, { kind: :live_url, url: "https://user:pass@example.org" },
      { kind: :live_url, url: "unreadable URL" }, { kind: :unknown },
      { kind: :file, blob_id: "one", source: TournamentExample::Graph.ref(:node, 12) },
      { kind: :file, blob_id: "one", source: CollectionExample::Graph.ref(:edge, 12) }
    ]
    invalid.each do |attrs|
      expect { described_class.new(**attributes, **attrs) }.to raise_error(ArgumentError)
    end
  end
end

RSpec.describe Pglpg::Knowledge::Selector do
  it "round-trips each selector with stable fields and preserves exact Unicode quote context" do
    exact = +"Öl auf Leinwand"
    quote = described_class.quote(exact:, prefix: "  ", suffix: ".", page: 7)
    exact.clear
    expect(quote.attributes.fetch(:exact)).to eq("Öl auf Leinwand")
    expect(quote.attributes.fetch(:prefix)).to eq("  ")
    expect([quote.inspect, quote.to_s].join).not_to include("Leinwand")
    all = [
      described_class.whole, described_class.page(7), described_class.paragraph(1),
      described_class.paragraph(1, page: 7), quote, described_class.offsets(start: 0, finish: 9),
      described_class.region(x: 0, y: 20, width: 40, height: 80, page: 7),
      described_class.media(start_ms: 0, end_ms: 500)
    ]
    expect(all.map(&:canonical).uniq.size).to eq(all.size)
    all.each do |selector|
      expect(described_class.load(selector.canonical)).to eq(selector)
      expect(selector.attributes).to be_frozen
      expect(selector.attributes.values).to all(be_frozen)
    end
    expect(quote.with(attributes: quote.attributes.to_a.reverse.to_h).canonical).to eq(quote.canonical)
  end

  it "requires positive page and paragraph numbers, non-empty ranges, valid units and nonblank quotes" do
    [
      -> { described_class.page(0) }, -> { described_class.paragraph(1, page: -1) },
      -> { described_class.paragraph(1.5) }, -> { described_class.quote(exact: " ") },
      -> { described_class.quote(exact: "a", prefix: 9) }, -> { described_class.quote(exact: "a\0b") },
      -> { described_class.offsets(start: 2, finish: 2) }, -> { described_class.offsets(start: -1, finish: 1) },
      -> { described_class.region(x: 0, y: 1, width: 0, height: 3) },
      -> { described_class.region(x: 0.5, y: 1, width: 1, height: 3) },
      -> { described_class.media(start_ms: 200, end_ms: 199) }, -> { described_class.new(:whole, { page: 3 }) },
      -> { described_class.whole.with(kind: :unknown) }, -> { described_class.load("[2, \"whole\", {}]") },
      -> { described_class.load("not json") }
    ].each { |build| expect(&build).to raise_error(ArgumentError) }
  end
end
