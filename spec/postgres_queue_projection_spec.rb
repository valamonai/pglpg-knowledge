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

  it "releases the session lock after failures and keeps distinct audiences independent" do
    with_store do |db|
      expect do
        store.synchronize(db, audience: "one") do
          store.synchronize(db, audience: "two") do
            expect(db.select_value("SELECT count(*) FROM pg_locks WHERE pid = pg_backend_pid() AND locktype = 'advisory'")).to eq(2)
            raise "interrupted"
          end
        end
      end.to raise_error("interrupted")
      expect(db.select_value("SELECT count(*) FROM pg_locks WHERE pid = pg_backend_pid() AND locktype = 'advisory'")).to eq(0)
      db.transaction do
        expect { store.synchronize(db, audience: "one") {} }.to raise_error(Pglpg::Knowledge::AdapterError)
      end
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

  it "restores UUID ordering and compact classifications" do
    stub_const("Pglpg::Knowledge::PostgresQueueProjection::CLASSIFICATION_THRESHOLD", 0)
    with_store do |db|
      ids = (1..4).reverse_each.map { |id| format("00000000-0000-0000-0000-%012x", id) }
      previous = checkpoint("one", "A", ids.take(2))
      classifications = ids.zip(["file/1", "file/10", "file/1", "declined"]).to_h
      store.publish(db, previous, audience: "one", revision: "A", classifications:)

      actual, flags = store.fetch(db, audience: "one", revision: "A")
      expect(actual.same_order?(previous)).to be(true)
      expect(actual.values).to eq(ids.take(2))
      expect(actual.include?(ids.last)).to be(false)
      expect(flags).to be_frozen
      expect(flags.keys).to eq(ids)
      expect(flags.each_key.to_a).to eq(ids)
      expect(flags.include?(ids.last)).to be(true)
      expect(flags[ids.first]).to eq("file/1").and be_frozen
      expect(flags["missing"]).to be_nil
      expect { flags.fetch("missing") }.to raise_error(KeyError)
      expect(flags.fetch("missing", "fallback")).to eq("fallback")
      expect(flags.fetch(ids.first)).to eq("file/1")
      expect(flags).to eq(classifications)
      matching = flags.keys_with_prefix("file/")
      expect(matching).to be_frozen
      expect(matching.size).to eq(3)
      expect(matching.any?).to be(true)
      expect(matching.include?(ids[2])).to be(true)
      expect(matching.include?(ids.last)).to be(false)
      expect(matching.to_a).to eq(ids.take(3))
      expect(flags.keys_with_prefix("missing")).to be_empty
      expect(flags.count_for("file/1")).to eq(2)
      expect(flags.count_for("file/100")).to eq(0)
      expect(flags.count_prefix("file/")).to eq(3)
      expect(flags.count_prefix("declined")).to eq(1)
      expect(flags.each_classification(prefix: "file/").to_a).to eq(["file/1", "file/10"])
      expect(flags.to_h).to eq(classifications)
      expect(flags.except(ids.last)).to eq(classifications.except(ids.last))

      db.execute("UPDATE ordered_queue SET classifications = classifications || 'corruption'")
      expect(store.fetch(db, audience: "one", revision: "A")).to be_nil
    end
  end

  it "rejects non-descending inputs" do
    expect { checkpoint("viewer", "v1", %w[a b]) }.to raise_error(ArgumentError)
    expect { checkpoint("viewer", "v1", %w[b b]) }.to raise_error(ArgumentError)
  end
end
