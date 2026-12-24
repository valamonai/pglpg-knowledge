# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Pglpg::Knowledge::PostgresQueueProjection do
  let(:store) { described_class.new(table: :ordered_queue, slots: 1) }
  let(:snapshot) { Pglpg::Knowledge::QueueSnapshot }

  def checkpoint(audience, revision, ids = %w[z b a])
    snapshot.from_ordered_ids(ids, audience:, revision:)
  end

  def with_store
    skip unless (url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"])

    stub_const("OrderedQueueRecord", Class.new(ActiveRecord::Base) { self.abstract_class = true })
    OrderedQueueRecord.establish_connection(url)
    OrderedQueueRecord.with_connection do |db|
      store.install(db)
      begin
        yield db
      ensure
        db.drop_table(:ordered_queue)
      end
    end
  ensure
    OrderedQueueRecord.remove_connection if defined?(OrderedQueueRecord)
  end

  it "limits storage and checks both revision and audience even after eviction" do
    with_store do |db|
      previous = checkpoint("one", "A")
      store.publish(db, previous, audience: "one", revision: "A", classifications: {"e" => "draft"})
      actual, flags = store.fetch(db, audience: "one", revision: "A")
      expect(actual.values).to eq(previous.values)
      expect(flags).to eq("e" => "draft")
      expect(flags.fetch("e")).to be_frozen
      expect(store.fetch(db, audience: "two", revision: "A")).to be_nil
      expect(store.fetch(db, audience: "one", revision: "B")).to be_nil
      store.publish(db, checkpoint("two", "A"), audience: "two", revision: "A")
      expect(store.fetch(db, audience: "one", revision: "A")).to be_nil
      expect(db.select_value("SELECT COUNT(*) FROM ordered_queue")).to eq(1)
    end
  end

  it "advances an unchanged order only from the expected revision" do
    with_store do |db|
      previous = checkpoint("one", "A")
      store.publish(db, previous, audience: "one", revision: "A")
      update = -> { store.publish(db, checkpoint("one", "B"), audience: "one", revision: "B", previous:, from: "A") }
      expect(update.call).to be(true)
      expect(update.call).to be(false)
      expect(store.fetch(db, audience: "one", revision: "B").first.values).to eq(previous.values)
      expect { store.publish(db, previous, audience: "two", revision: "A") }.to raise_error(Pglpg::Knowledge::StaleReview)
      expect { db.transaction { store.publish(db, previous, audience: "one", revision: "A") } }
        .to raise_error(Pglpg::Knowledge::AdapterError)
    end
  end

  it "rejects non-descending inputs" do
    expect { checkpoint("viewer", "v1", %w[a b]) }.to raise_error(ArgumentError)
    expect { checkpoint("viewer", "v1", %w[b b]) }.to raise_error(ArgumentError)
  end
end
