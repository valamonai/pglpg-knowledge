# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Pglpg::Knowledge::QueueSnapshot do
  let(:ids) { [9, 7, 5, 3].map { |n| Pglpg::Knowledge::QuestionId.new(n) } }
  let(:session) do
    items = ids.map { |id| double(question: double(id: id)) }
    double(each_review_question: items.each)
  end
  let(:revision) { -> { "one" } }
  subject(:snapshot) do
    described_class.build(session, audience: "reader", revision:) { |item| item.question.id != ids[1] }
  end

  it "keeps authorized page boundaries and next links in descending order" do
    expect(snapshot.size).to eq(3)
    expect(snapshot.page(offset: 1, limit: 3)).to eq(ids.last(2))
    expect(snapshot.page(offset: 4, limit: 1)).to eq([])
    expect(snapshot.following(ids.first)).to eq(ids[2])
    expect(snapshot.following(ids.last)).to be_nil
    expect(snapshot.following(ids[1])).to eq(ids.first)
    expect(snapshot.valid?(audience: "reader", revision: "one")).to be(true)
    expect(snapshot.valid?(audience: "other", revision: "one")).to be(false)
    expect(snapshot.valid?(audience: "reader", revision: "two")).to be(false)
  end

  it "retains immutable values and only wraps the requested identifiers" do
    input = [+"9", +"7", +"5"]
    expect(Pglpg::Knowledge::QuestionId).to receive(:new).twice.and_call_original
    view = described_class.from_ordered_ids(input, audience: "reader", revision: "one")
    input.first.replace("1")
    view.values.clear
    expect(view.values).to eq(%w[9 7 5])
    expect(view.values).to all(be_frozen)
    expect(view.page(offset: 1, limit: 2).map(&:value)).to eq(%w[7 5])
  end

  it "packs UUID orders and refreshes small changes without mutating the previous order" do
    values = (1..4).reverse_each.map { |id| format("00000000-0000-0000-0000-%012x", id) }
    view = described_class.from_ordered_ids(values, audience: "reader", revision: "one")
    removed = Pglpg::Knowledge::QuestionId.new(values[1])
    added = Pglpg::Knowledge::QuestionId.new("00000000-0000-0000-0000-000000000005")
    affected = [removed, added]
    allow(session).to receive(:review_questions).with(affected).and_return(added => true)

    refreshed = view.refresh(session, audience: "reader", from: "one", revision: -> { "two" }, affected:) { true }

    expect(view.values).to eq(values)
    expect(refreshed.values).to eq([added.value, values[0], values[2], values[3]])
    expect(refreshed.include?(added)).to be(true)
    expect(refreshed.include?(removed)).to be(false)
    expect(refreshed.following(added).value).to eq(values[0])
    expect(refreshed.same_order?(view)).to be(false)
  end

  it "validates each preordered ID and compares its normalized representation" do
    [nil, "", " ", -1, 0].each do |invalid|
      expect { described_class.from_ordered_ids([invalid], audience: "reader", revision: "one") }
        .to raise_error(ArgumentError)
    end
    expect { described_class.from_ordered_ids([10, 9], audience: "reader", revision: "one") }
      .to raise_error(ArgumentError)
  end

  it "rejects invalid pagination and out-of-order streams" do
    [0, 1.5, 501].each { |n| expect { snapshot.page(offset: 0, limit: n) }.to raise_error(ArgumentError) }
    expect { snapshot.page(offset: -1, limit: 1) }.to raise_error(ArgumentError)
    allow(session).to receive(:each_review_question).and_return(session.each_review_question.to_a.reverse.each)
    expect { described_class.build(session, audience: "reader", revision:) { true } }.to raise_error(ArgumentError)
  end

  it "rejects missing or changing versions" do
    versions = ["one", "two"]
    expect { described_class.build(session, audience: "reader", revision: -> { versions.shift }) { true } }
      .to raise_error(Pglpg::Knowledge::StaleReview)
    expect { described_class.build(session, audience: "reader", revision: -> {}) { true } }
      .to raise_error(Pglpg::Knowledge::AccessDenied)
  end

  it "reauthorizes only affected IDs, preserving ordering and the prior snapshot" do
    added = Pglpg::Knowledge::QuestionId.new(8)
    affected = [ids.first, ids[1], added]
    items = [ids[1], added].to_h { |id| [id, double(question: double(id: id))] }
    expect(session).to receive(:review_questions).with(affected).and_return(items)

    refreshed = snapshot.refresh(session, audience: "reader", from: "one", revision: -> { "two" }, affected:) do |item|
      item.question.id == added
    end

    expect(refreshed.page(offset: 0, limit: 10)).to eq([added, ids[2], ids[3]])
    expect(refreshed.valid?(audience: "reader", revision: "two")).to be(true)
    expect(snapshot.page(offset: 0, limit: 10)).to eq([ids[0], ids[2], ids[3]])
  end

  it "rejects a mismatched audience or a revision that changes during refresh" do
    expect do
      snapshot.refresh(session, audience: "other", from: "one", revision:, affected: []) { true }
    end.to raise_error(Pglpg::Knowledge::AccessDenied)

    versions = ["two", "three"]
    expect do
      snapshot.refresh(session, audience: "reader", from: "one", revision: -> { versions.shift }, affected: []) { true }
    end.to raise_error(Pglpg::Knowledge::StaleReview)
  end
end
