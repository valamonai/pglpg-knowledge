# frozen_string_literal: true

require_relative "spec_helper"
require_relative "support/scorecards"

RSpec.describe "Recording assertions" do
  include_context "scorecards"

  it "keeps existing assertions and their recording times when observation columns are added" do
    original = record
    connection = db.lease_connection
    # Reproduce the earlier layout on the disposable table. Every record in
    # this fixture has unknown event and observation times.
    connection.remove_column(rows.table_name, :event_at)
    connection.remove_column(rows.table_name, :observed_through)
    connection.change_column_default(rows.table_name, :created_at, -> { "now()" })

    connection.add_column(rows.table_name, :event_at, :datetime, precision: 6)
    connection.add_column(rows.table_name, :observed_through, :datetime, precision: 6)
    connection.change_column_default(rows.table_name, :created_at, -> { "statement_timestamp()" })
    rows.reset_column_information
    expect(reader.assertion(original.assertion_id)).to eq(original)
    expect(record).to eq(original)
    expect(totals).to eq([1, 1, 1, 1])
  ensure
    # The surrounding fixture rolls the DDL back. Do not reuse SELECT *
    # plans prepared with the migrated column order in later examples.
    rows.reset_column_information
  end

  it "reuses a claim while keeping each independent source and every field reference" do
    first = record
    other = record(source_revision: add_card("card-2"))
    alternative = record(statement: count(3), source_revision: add_card("card-3"))
    batch = reader.assertion_claims([first.assertion_id, other.assertion_id, first.assertion_id])
    expect(batch.keys).to match_array([first.assertion_id, other.assertion_id])
    expect(batch[first.assertion_id].last.ref).to eq(first.claim)
    expect(batch[other.assertion_id].first).to eq(other)
    expect { reader.assertion_claims([first.assertion_id] * 501) }.to raise_error(ArgumentError)
    expect(first.claim).to eq(other.claim)
    expect(first.claim).not_to eq(alternative.claim)
    expect(totals).to eq([3, 3, 2, 3])
    expect([first, other, alternative].map(&:assertion_id).uniq.size).to eq(3)
    expect(first.actor_id).to eq("editor")
    expect(first.fields).to eq(fields)
    expect(first.fields).to be_frozen
    expect(first.fields.first).to be_frozen
    expect(first.statement).to eq(candidate)
    expect(reader.assertion(first.assertion_id)).to eq(first)
    expect(edges.map { |r| r.fetch(:e)[:assertion_id] }).to match_array(rows.ids)
    expect(events.pluck(:action).uniq).to eq(["assertion_recorded"])
  end

  it "retains the first activity and actor on retry while allowing new revisions and mappings" do
    first = record
    retry_session = host.bind(graph.for(viewer: RecordingExample::Viewer.new("another", 3, true)))
    expect(retry_session.record(**input, activity: "retry")).to eq(first)
    newer = record(source_revision: add_card("card/v2"))
    mapping = record(mapping: "other/v1")
    expect([first, newer, mapping].map(&:assertion_id).uniq.size).to eq(3)
    expect(totals).to eq([3, 3, 1, 3])
    expect(session.assertion(first.assertion_id).activity).to eq("activity/1")
  end

  it "uses the returned fresh assertion and looks up the immutable row on retry" do
    lookups = []
    listener = lambda do |*, payload|
      sql = payload.fetch(:sql)
      lookups << sql if sql.start_with?("SELECT") &&
                        sql.include?('FROM "score_assertions"') && sql.include?('"score_assertions"."mapping"')
    end

    first = ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { record }
    expect(lookups).to be_empty
    retry_record = ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { record(activity: "retry") }
    expect(lookups.size).to eq(1)
    expect(retry_record).to eq(first)
  end

  it "rejects a newly inserted assertion hidden by the active model scope" do
    rows.where.not(actor_id: "editor").scoping do
      expect { record }.to raise_error(Pglpg::Knowledge::AccessDenied)
    end

    expect(totals).to eq([0, 0, 0, 0])
  end

  it "preserves the filter of an explicitly scoped assertion store" do
    record
    model = rows.where.not(actor_id: "editor")
    store = Pglpg::Knowledge::PostgresAssertions.new(model:)
    attributes = rows.first.attributes.symbolize_keys.except(:id).merge(mapping: "other/v1")

    expect do
      db.transaction(requires_new: true) { store.append(attributes) }
    end.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "retains immutable observation provenance on the assertion" do
    observed_at = Time.new(2026, 2, 1, 14, 45, 0, "+03:00")
    options = { stance: :refutes, confidence: 0.25, observed_at:, locators: ["page 2", "row 7"],
                import_key: "import/score-1", metadata: { classification: ["unverified"] } }
    first = record(**options)
    expect(first.to_h).to include(options.merge(observed_at: observed_at.getutc, metadata: { "classification" => ["unverified"] }))
    expect(first.metadata.fetch("classification").first).to be_frozen
    expect(first.locators.first).to be_frozen
    expect(reader.assertion(first.assertion_id)).to eq(first)
    expect(record(**options, activity: "retry")).to eq(first)
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "scopes an import key to the project regardless of mapping or source revision" do
    first = record(import_key: "key/1")
    [{ mapping: "different" }, { source_revision: add_card("card/v2") },
     { confidence: 1 }, { statement: count(8) }].each do |change|
      expect { record(import_key: "key/1", **change) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    end
    expect(totals).to eq([1, 1, 1, 1])
    second = record(import_key: "key/2")
    expect(second.claim).to eq(first.claim)
    expect(second.assertion_id).not_to eq(first.assertion_id)
    expect(totals).to eq([2, 2, 1, 2])
  end

  it "requires an explicit observation grant and validates its protected inputs" do
    allow(host).to receive(:record_observation?).and_return(false)
    expect { record(metadata: { note: "private" }) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { record(stance: :invalid) }.to raise_error(ArgumentError)
    expect { record(confidence: Float::NAN) }.to raise_error(ArgumentError)
    expect { record(observed_at: "yesterday") }.to raise_error(ArgumentError)
    expect { record(locators: [nil]) }.to raise_error(ArgumentError)
    expect { record(metadata: { score: 1, "score" => 2 }) }.to raise_error(ArgumentError)
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "rejects attempts to reuse a mapping for different inputs and rolls back any extra claim" do
    first = record
    [{ statement: count(7) }, { fields: ["other"] }, { extractor: "rules/v2" }].each do |change|
      expect { record(**change) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    end
    expect(totals).to eq([1, 1, 1, 1])
    expect(session.assertion(first.assertion_id)).to eq(first)
  end

  it "accepts an incomplete scope for ingestion but rejects invalid statements before writing" do
    expect { record(statement: candidate.to_attributes.merge(value: -1)) }.to raise_error(Pglpg::Knowledge::InvalidStatement)
    expect { record(fields: []) }.to raise_error(ArgumentError)
    expect(totals).to eq([0, 0, 0, 0])
    item = record(statement: candidate.to_attributes.merge(qualifiers: {}))
    expect(session.keys(item.statement).scope).to be_nil
  end

  it "supports an entity target without materializing a direct accepted fact" do
    venue = context.insert_node(:Venue)
    place = TournamentExample::Vocabulary.build(subject: match_ref, property: :played_at, value: venue)
    item = record(statement: place)
    expect(reader.assertion(item.assertion_id).statement.value).to eq(venue)
    expect(context.find(item.claim)).to be_label(:CanonicalStatement)
    expect(edges.first.fetch(:e).target).to eq(item.claim)
  end

  it "fails closed for a missing or hidden source, a denied mapping, and an untrusted writer" do
    hidden = add_card("hidden", level: 4, node_level: 1)
    low = host.bind(graph.for(viewer: RecordingExample::Viewer.new("low", 1, true)))
    hidden_node = add_card("hidden-node", level: 1, node_level: 2)
    ["missing", hidden, hidden_node].each do |key|
      expect { low.record(**input, source_revision: key) }.to raise_error(Pglpg::Knowledge::AccessDenied, "assertion unavailable")
    end
    expect { reader.record(**input) }.to raise_error(Pglpg::Knowledge::AccessDenied, "assertion unavailable")
    allow(host).to receive(:record?).and_return(false)
    expect { record }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "keeps an inaccessible assertion indistinguishable from a missing one even when the claim is visible" do
    public_item = record
    hidden = record(source_revision: add_card("private", level: 2, node_level: 1))
    expect(hidden.claim).to eq(public_item.claim)
    expect(reader.assertion(hidden.assertion_id)).to be_nil
    expect(reader.assertion(Pglpg::Knowledge::AssertionId.new(88_888))).to be_nil
    expect(reader.current_claim(hidden.assertion_id)).to be_nil
    expect(reader.assertion(public_item.assertion_id)).to eq(public_item)
    allow(host).to receive(:allowed_ids).and_return([])
    expect(reader.assertion(public_item.assertion_id)).to be_nil
  end

  it "applies a row policy during append and each subsequent batch read" do
    def host.allowed_assertion_rows(rows:, context:, **)
      rows.select { |_row| context.viewer.level >= 2 }
    end

    item = record
    expect(session.assertion_claims([item.assertion_id]).keys).to eq([item.assertion_id])
    expect(reader.assertion_claims([item.assertion_id])).to be_empty
    allow(host).to receive(:allowed_assertion_rows).and_return([])
    expect { record(source_revision: add_card("excluded")) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "keeps a restricted-only claim hidden and refuses to lower its visibility on collision" do
    item = record(source_revision: add_card("restricted", level: 2))
    low = graph.for(viewer: RecordingExample::Viewer.new("low", 1, true))
    expect(low.find(item.claim)).to be_nil
    expect(low.match.node(:c, :CanonicalStatement).count).to eq(0)
    expect { host.bind(low).record(**input) }.to raise_error(Pglpg::Knowledge::AccessDenied, "assertion unavailable")
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "requires visibility of both the assertion edge and the complete statement" do
    item = record
    edge = edges.first.fetch(:e)
    context.update_edge(edge.ref, attrs: { level: 3 })
    expect(reader.assertion(item.assertion_id)).to be_nil
    context.update_edge(edge.ref, attrs: { level: 1 })
    context.update_node(team, attrs: { level: 2 })
    expect(reader.assertion(item.assertion_id)).to be_nil
  end

  it "keeps a snapshot stable across redirects and restores a lost projection idempotently" do
    old = record
    newer = record(statement: count(3), source_revision: add_card("newer"))
    snapshot = [old.assertion_id, old.claim, old.statement]
    host.redirects[old.claim] = newer.claim
    expect(session.current_claim(old.assertion_id)).to eq(newer.claim)
    original = context.find_edge(:ASSERTS, assertion_id: old.assertion_id.to_s.to_i)
    context.delete_edge(original.ref)
    expect(reader.assertion(old.assertion_id)).to be_nil
    expect { reader.reproject(old.assertion_id) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    2.times { expect(session.reproject(old.assertion_id)).to eq(old) }
    restored = context.find_edge(:ASSERTS, assertion_id: old.assertion_id.to_s.to_i)
    expect([restored.source, restored.target, restored.properties]).to eq([original.source, original.target, original.properties])
    expect(session.assertion(old.assertion_id).to_h.values_at(:assertion_id, :claim, :statement)).to eq(snapshot)
    expect(totals).to eq([2, 3, 2, 2])
    context.update_node(newer.claim, attrs: { level: 3 })
    expect(reader.current_claim(old.assertion_id)).to be_nil
    expect(reader.assertion(old.assertion_id)).to eq(old)
    host.redirects[old.claim] = restored.ref
    expect(reader.current_claim(old.assertion_id)).to be_nil
  end

  it "never redirects an existing keyed edge to different endpoints" do
    first = record
    other = record(statement: count(3), source_revision: add_card("card-2"))
    key = { assertion_id: first.assertion_id.to_s.to_i }
    expect do
      context.trusted_writer.upsert_edge(:ASSERTS, key:, from: first.source, to: other.claim)
    end.to raise_error(Pglpg::WriteRejected)
    expect(context.find_edge(:ASSERTS, **key).target).to eq(first.claim)
    context.delete_edge(context.find_edge(:ASSERTS, **key).ref)
    context.trusted_writer.insert_edge(:ASSERTS, from: first.source, to: other.claim, properties: key)
    expect(session.assertion(first.assertion_id)).to be_nil
    expect { session.reproject(first.assertion_id) }.to raise_error(Pglpg::Knowledge::AccessDenied)
  end

  it "rejects direct row edits and deletes at the database boundary" do
    record
    expect do
      db.transaction(requires_new: true) { rows.update_all(actor_id: "changed") }
    end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
    expect do
      db.transaction(requires_new: true) { rows.delete_all }
    end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
    expect(rows.first.actor_id).to eq("editor")
  end

  it "rolls back the canonical claim, links, assertion and audit event after a failure inside a caller transaction" do
    allow(host).to receive(:append).and_wrap_original do |original, **args|
      original.call(**args)
      raise "audit failed"
    end
    expect { record }.to raise_error("audit failed")
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "rolls back new rows and links when the graph policy refuses the assertion edge" do
    allow(RecordingExample::Policy).to receive(:authorize?).and_wrap_original do |method, request|
      request.type != :ASSERTS && method.call(request)
    end
    expect { record }.to raise_error(Pglpg::Knowledge::AccessDenied, "assertion unavailable")
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "requires the host to use the same connection for the assertion table" do
    connection = db.lease_connection
    allow(rows).to receive(:lease_connection).and_return(Object.new)
    expect { record }.to raise_error(Pglpg::Knowledge::AdapterError, /graph connection/)
    expect(connection.transaction_open?).to be(true)
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "rejects source remapping, stale identity domains and logical IDs of the wrong type" do
    item = record
    add_card(revision)
    expect { record }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(session.assertion(item.assertion_id)).to be_nil
    expect { session.assertion(Pglpg::Knowledge::QuestionId.new(1)) }.to raise_error(ArgumentError)
    allow(host).to receive(:identity_domain).and_return("new")
    expect { record }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "does not repair a hidden edge or return a visible result after a denied retry" do
    item = record
    edge = edges.first.fetch(:e)
    context.update_edge(edge.ref, attrs: { level: 3 })
    low = host.bind(graph.for(viewer: RecordingExample::Viewer.new("low", 1, true)))
    expect { low.record(**input) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { low.reproject(item.assertion_id) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(session.assertion(item.assertion_id)).to eq(item)
    expect(context.find(edge.ref).attrs.fetch(:level)).to eq(3)
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "obeys rollback by the surrounding host transaction" do
    input
    db.transaction(requires_new: true) do
      record
      expect(totals).to eq([1, 1, 1, 1])
      raise ActiveRecord::Rollback
    end
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "converges on a single assertion and audit under an overlapping retry", :concurrent do
    results = race(input, input)
    expect(results.uniq.size).to eq(1)
    expect(results.first).to be_a(Pglpg::Knowledge::Assertion)
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "converges on the original observation in concurrent import retries", :concurrent do
    options = input.merge(import_key: "stable/1", confidence: 0.75, locators: ["page 2"], stance: :supports)
    results = race(options, options.merge(activity: "retry"))
    expect(results.uniq.size).to eq(1)
    expect(results.first.import_key).to eq("stable/1")
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "refuses competing endpoints for a single source mapping without leaving an orphan", :concurrent do
    results = race(input, input.merge(statement: count(3)))
    expect(results.count(:refused)).to eq(1)
    winner = results.grep(Pglpg::Knowledge::Assertion).fetch(0)
    expect(session.assertion(winner.assertion_id)).to eq(winner)
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "shares the canonical claim when two independent sources arrive together", :concurrent do
    results = race(input, input.merge(source_revision: add_card("second")))
    expect(results.map(&:claim).uniq.size).to eq(1)
    expect(results.map(&:assertion_id).uniq.size).to eq(2)
    expect(totals).to eq([2, 2, 1, 2])
  end
end
