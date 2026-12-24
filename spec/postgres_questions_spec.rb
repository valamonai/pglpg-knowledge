# frozen_string_literal: true

require_relative "spec_helper"
require_relative "support/scorecards"

RSpec.describe Pglpg::Knowledge::PostgresQuestions do
  include_context "scorecards"

  let(:questions) { QuestionExample::Question }
  let(:memberships) { QuestionExample::Membership }
  let(:contributions) { QuestionExample::Contribution }
  let(:decisions) { {} }
  let(:host) do
    QuestionExample::Host.new(resolution: lambda do |question_id:, latest_resolution_id:, effective_acceptance_id:, **|
      decisions[[question_id, latest_resolution_id, effective_acceptance_id]]
    end)
  end

  def create_fixtures
    RecordingExample.create!
    QuestionExample.create!
  end

  def drop_extra_tables
    [contributions, memberships, questions].each { |model| db.lease_connection.drop_table(model.table_name) }
  end

  def publish_card(key, statement, level: 1)
    record(statement:, source_revision: add_card(key, level:))
  end

  def snapshot(accepted, question: session.questions.to_a.fetch(0))
    latest, effective = SecureRandom.uuid, SecureRandom.uuid
    questions.find(question.id.value).update!(latest_resolution_id: latest, effective_acceptance_id: effective)
    decisions[[question.id, latest, effective]] =
      Pglpg::Knowledge::ResolutionSnapshot.new(question.candidates.map(&:claim), accepted)
    question.id
  end

  def sizes = [questions.count, memberships.count, contributions.count]

  it "uses returned question and contribution rows, then locks an existing contribution on replay" do
    selects = []
    listener = lambda do |*, payload|
      sql = payload.fetch(:sql)
      selects << sql if sql.start_with?("SELECT")
    end

    first = ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { record }
    expect(selects).not_to include(match(/FROM "score_contributions".*FOR UPDATE/))
    expect(selects).not_to include(match(/FROM "score_questions".*"scope_digest"/))
    expect(selects).not_to include(match(/FROM "score_questions".*FOR UPDATE/))
    expect(selects).not_to include(match(/FROM "score_memberships"/))

    selects.clear
    ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { publish_card("matching", count(5)) }
    expect(selects).to include(match(/FROM "score_questions".*FOR UPDATE/))

    selects.clear
    ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { session.reproject(first.assertion_id) }
    expect(selects).to include(match(/FROM "score_contributions".*FOR UPDATE/))
    expect(selects).to include(match(/FROM "score_questions".*"scope_digest"/))
    expect(sizes).to eq([1, 1, 2])
    expect(questions.first.lock_version).to eq(2)
  end

  it "can insert a fresh contribution with its membership in a single write" do
    allow(described_class).to receive(:new).and_wrap_original do |build, **options|
      build.call(**options, insert_bound_contributions: true)
    end
    writes = []
    listener = lambda do |*, payload|
      sql = payload.fetch(:sql)
      writes << sql if sql.match?(/(?:INSERT INTO|UPDATE) "score_contributions"/)
    end

    first = ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { record }
    expect(writes.size).to eq(1)
    expect(writes.first).to match(/INSERT INTO "score_contributions" .*"membership_id"/)
    expect(contributions.find(first.assertion_id.value).membership_id).to eq(memberships.sole.id)
    expect(session.reproject(first.assertion_id)).to eq(first)
    expect(questions.sole.lock_version).to eq(1)
    expect(sizes).to eq([1, 1, 1])
  end

  it "rejects a fresh contribution hidden by the active model scope" do
    contributions.where.not(membership_id: nil).scoping do
      expect { record }.to raise_error(ActiveRecord::RecordNotFound)
    end

    expect(sizes).to eq([0, 0, 0])
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "preserves five reports as four claim memberships in three scopes with one genuine disagreement" do
    first = record
    second = publish_card("second", count(5))
    publish_card("away", count(3, team: context.insert_node(:Concept)))
    publish_card("later", count(7, period: "second half"))
    rival = publish_card("other", count(4))

    expect(sizes).to eq([3, 4, 5])
    result = session.questions.pending.for_subject(match_ref)
    expect(result.count).to eq(3)
    expect(result.to_a.flat_map(&:conflicts)).to eq([[first.claim, rival.claim]])
    question = result.to_a.find(&:conflicting?)
    expect(question.id).to be_a(Pglpg::Knowledge::QuestionId)
    expect(result.find(question.id)).to eq(question)
    expect(question.candidates.first.assertion_ids).to eq([first.assertion_id, second.assertion_id])
    expect(question.counts.to_h).to eq(reports: 3, sources: 0, evidence: 0)
    expect(question.candidates.first.counts.reports).to eq(2)
    expect(question).not_to respond_to(:lock_version)
    expect(question.candidates).to be_frozen
  end

  it "retains incomplete assertions outside questions and distinguishes overlap, uncertainty and disjoint values" do
    incomplete = record(statement: candidate.to_attributes.merge(qualifiers: {}))
    expect(session.assertion(incomplete.assertion_id)).to eq(incomplete)
    expect(sizes).to eq([0, 0, 1])
    first = publish_card("exact", count(5))
    values = Pglpg::Statements::Values
    publish_card("minimum", count(values.quantity(min: 3)))
    publish_card("unknown", count(values.unknown))
    expect(session.questions.to_a.first.conflicts).to be_empty
    extra = publish_card("range", count(values.quantity(min: 7, max: 9)))
    expect(session.questions.to_a.first.conflicts).to eq([[first.claim, extra.claim]])
  end

  it "keeps non-separator qualifiers in the full claim identity" do
    first = record
    second = publish_card("annotation", candidate.to_attributes.merge(
      qualifiers: { team:, period: "first half", scorecard: "signed" }
    ))
    expect(first.claim).not_to eq(second.claim)
    expect(sizes).to eq([1, 2, 2])
    expect(session.questions.to_a.first).not_to be_conflicting
  end

  it "supports several accepted participants in a defined empty scope" do
    claims = %w[a b].map do |key|
      player = context.insert_node(:Player)
      publish_card(key, { subject: match_ref, property: :participant, value: player }).claim
    end
    id = snapshot(claims)
    result = session.questions.find(id)
    expect(result.property).to eq(:participant)
    expect(result.effective_acceptance).to eq(claims)
    expect(result).not_to be_conflicting
    expect(result).not_to be_pending
  end

  it "deduplicates reports, attributed sources and evidence independently, applying viewer grants first" do
    # Two mappings in a single report and a second report share the same original source.
    record
    record(mapping: "other")
    publish_card("independent", count(4))
    allow(host).to receive(:provenance) do |assertions:, context:, **|
      assertions.to_h do |item|
        evidence = context.viewer.level > 1 ? %w[p1 p2] : %w[p1]
        [item.assertion_id, Pglpg::Knowledge::Provenance.new(item.source_revision, %w[scorebook], evidence)]
      end
    end
    expect(session.questions.to_a.first.counts.to_h).to eq(reports: 2, sources: 1, evidence: 2)
    result = reader.questions.to_a.first
    expect(result.counts.to_h).to eq(reports: 2, sources: 1, evidence: 1)
    expect(result.candidates.map { |c| c.counts.reports }).to eq([1, 1])
  end

  it "does not let restricted reports influence a visible page, conflict, count, lookup or pending status" do
    original = record
    id = snapshot([original.claim])
    query = reader.questions.per(1)
    before = query.to_a
    publish_card("hidden alternative", count(4), level: 2)
    publish_card("hidden scope", count(2, period: "extra time"), level: 2)
    hidden = session.questions.to_a.find { |q| q.id != id }.id
    expect(session.questions.pending.count).to eq(2)
    expect(query.to_a).to eq(before)
    expect(query.count).to eq(1)
    expect(query.page(2).to_a).to be_empty
    expect(query.find(hidden)).to be_nil
    expect(query.find(Pglpg::Knowledge::QuestionId.new("unknown"))).to be_nil
    expect(query.pending.count).to eq(0)
    expect(query.find(id).effective_acceptance).to eq([original.claim])
    expect(query.find(id)).not_to be_conflicting
  end

  it "rechecks assertion grants, the graph edge, subject, domain and project when executing a saved query" do
    item = record
    query = reader.questions
    id = query.to_a.first.id
    edge = context.find_edge(:ASSERTS, assertion_id: item.assertion_id.value.to_i)
    context.update_edge(edge.ref, attrs: { level: 2 })
    expect(query.find(id)).to be_nil
    context.update_edge(edge.ref, attrs: { level: 1 })
    context.update_node(team, attrs: { level: 2 })
    expect(query.count).to eq(0)
    context.update_node(team, attrs: { level: 1 })
    expect(query.count).to eq(1)
    allow(host).to receive(:allowed_ids).and_wrap_original do |original, **args|
      args[:kind] == :assertions ? [] : original.call(**args)
    end
    expect(query.to_a).to be_empty
    allow(host).to receive(:identity_domain).and_return("other")
    expect { query.count }.to raise_error(Pglpg::Knowledge::AccessDenied)
    allow(host).to receive(:project?).and_return(false)
    expect { query.to_a }.to raise_error(Pglpg::Knowledge::AccessDenied)
  end

  it "reopens only for a fresh disagreement and retains the standing answer and both pointers" do
    first = record
    publish_card("considered", count(4))
    id = snapshot([first.claim])
    prior = questions.find(id.value)
    publish_card("matching", count(5))
    publish_card("compatible", count(Pglpg::Statements::Values.quantity(min: 3)))
    expect(session.questions.pending.find(id)).to be_nil
    expect(session.questions.find(id).state).to eq(:reviewed)
    publish_card("disagreement", count(6))
    reopened = session.questions.pending.find(id)
    expect(reopened.effective_acceptance).to eq([first.claim])
    expect(reopened.counts.reports).to eq(5)
    updated = questions.find(id.value)
    expect(updated.lock_version).to eq(prior.lock_version + 3)
    expect(updated.latest_resolution_id).to eq(prior.latest_resolution_id)
    expect(updated.effective_acceptance_id).to eq(prior.effective_acceptance_id)
    updated.update!(effective_acceptance_id: SecureRandom.uuid)
    expect(session.questions.find(id).effective_acceptance).to be_empty
  end

  it "replaces current membership after revision without losing history, changing URLs or guessing version order" do
    first = record
    initial = session.questions.to_a.first
    host.retired << first.source_revision
    newer = publish_card("card/revised", count(6))
    expect(session.questions.find(initial.id).candidates.map(&:claim)).to eq([newer.claim])
    session.reproject(first.assertion_id)
    expect(sizes).to eq([1, 1, 2])
    expect(session.assertion(first.assertion_id)).to eq(first)
    expect(session.questions.find(initial.id).counts.reports).to eq(1)
    expect(events.last.action).to eq("question_reindexed")
    version = questions.first.lock_version
    session.reproject(first.assertion_id)
    expect(record).to eq(first)
    expect(questions.first.lock_version).to eq(version)
    host.retired << newer.source_revision
    session.reproject(newer.assertion_id)
    expect(session.questions.find(initial.id)).to be_nil
    publish_card("card/final", count(1))
    expect(session.questions.to_a.first.id).to eq(initial.id)
  end

  it "rebuilds the same memberships after a subject merge without changing original provenance" do
    first = record
    target = context.insert_node(:Match)
    second = publish_card("second", count(5, subject: target))
    third = publish_card("third", count(4, subject: target))
    destination = session.questions.for_subject(target).to_a.first
    host.redirects[first.claim] = second.claim
    expect(session.questions.for_subject(match_ref).count).to eq(0)
    session.reproject(first.assertion_id)
    expect(session.assertion(first.assertion_id)).to eq(first)
    expected = session.questions.to_a
    expect(expected.map(&:id)).to eq([destination.id])
    expect(expected.first.counts.reports).to eq(3)
    expect(sizes).to eq([2, 2, 3])
    contributions.delete_all
    memberships.delete_all
    [third, second, first].each { |item| session.reproject(item.assertion_id) }
    expect(session.questions.to_a).to eq(expected)
    expect(sizes).to eq([2, 2, 3])
    host.redirects[first.claim] = nil
    expect { session.reproject(first.assertion_id) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(session.questions.find(destination.id).counts.reports).to eq(2)
  end

  it "omits ineligible contributions before comparison and never reuses an invisible acceptance" do
    first = record
    second = publish_card("other", count(4))
    id = snapshot([second.claim])
    expect(reader.questions.find(id).effective_acceptance).to eq([second.claim])
    allow(host).to receive(:provenance).and_wrap_original do |method, **args|
      method.call(**args).slice(first.assertion_id)
    end
    question = reader.questions.find(id)
    expect(question.effective_acceptance).to be_empty
    expect(question).to be_pending
    expect(question).not_to be_conflicting
    expect(question.counts.reports).to eq(1)
    allow(host).to receive(:provenance).and_return({})
    expect(reader.questions.find(id)).to be_nil
    expect(reader.questions.count).to eq(0)
  end

  it "keeps the same subject and property separate across identity domains" do
    first = record
    id = session.questions.to_a.first.id
    allow(host).to receive(:identity_domain).and_return("alternate")
    other = host.bind(context)
    second = other.record(**input)
    expect(other.questions.count).to eq(1)
    expect(other.questions.find(id)).to be_nil
    expect(first.claim).not_to eq(second.claim)
    expect(sizes).to eq([2, 2, 2])
  end

  it "rejects a partial rebuild without write access or a shared transaction" do
    item = record
    host.retired << item.source_revision
    expect { reader.reproject(item.assertion_id) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(sizes).to eq([1, 1, 1])
    allow(contributions).to receive(:lease_connection).and_return(Object.new)
    expect { publish_card("other", count(4)) }.to raise_error(Pglpg::Knowledge::AdapterError, /graph connection/)
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "issues a bounded number of graph reads for matching reports and batches the source and grant lookups" do
    record
    statements = []
    # Notifications also include schema discovery and work from other connections.
    connection = db.lease_connection
    counter = lambda do |*args|
      payload = args.last
      next unless payload[:connection].equal?(connection) && payload[:name] != "SCHEMA"

      statements << payload[:sql] if payload[:sql].start_with?("SELECT")
    end
    measure = lambda do
      statements.clear
      db.uncached do
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { reader.questions.to_a }
      end
      statements.size
    end
    reader.questions.to_a
    baseline = measure.call
    expect(baseline).to be_positive
    5.times { |i| publish_card("extra-#{i}", count(5)) }
    expect(host).to receive(:fetch_many).once.and_call_original
    expect(host).to receive(:allowed_ids).with(hash_including(kind: :assertions)).once.and_call_original
    # The example source directory checks the grant again on fetch.
    expect(host).to receive(:allowed_ids).with(hash_including(kind: :sources)).twice.and_call_original
    expect(measure.call).to eq(baseline)
  end

  it "refuses a digest collision, preserving the original group and rolling back the new observation" do
    record
    questions.first.update!(scope_canonical: "different")
    expect { publish_card("other", count(4)) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(sizes).to eq([1, 1, 1])
    expect(totals).to eq([1, 1, 1, 1])
    expect(session.questions.count).to eq(0)
  end

  it "rolls membership back with provenance if audit fails" do
    allow(host).to receive(:append).and_raise("audit failure")
    expect { record }.to raise_error("audit failure")
    expect(sizes).to eq([0, 0, 0])
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "converges on one question and one membership per candidate across simultaneous imports", :concurrent do
    items = race(input, input.merge(source_revision: add_card("b")),
                 input.merge(source_revision: add_card("c"), statement: count(4)))
    expect(items.grep(Pglpg::Knowledge::Assertion).size).to eq(3)
    expect(sizes).to eq([1, 2, 3])
    expect(questions.first.lock_version).to eq(3)
    result = session.questions.to_a.first
    expect(result.conflicts.size).to eq(1)
    expect(result.counts.reports).to eq(3)
    expect { record }.not_to change { questions.first.lock_version }
  end
end
