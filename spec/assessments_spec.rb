# frozen_string_literal: true

require_relative "spec_helper"
require_relative "support/scorecards"

RSpec.describe Pglpg::Knowledge::PostgresAssessments do
  include_context "scorecards"

  class AssessmentRow < RecordingExample::Database
    self.table_name = "score_assessments"
  end

  let(:host) { QuestionExample::Host.new }
  let(:store) { described_class.new(model: AssessmentRow) }

  def create_fixtures
    RecordingExample.create!
    QuestionExample.create!
    described_class.create_table!(db.lease_connection, table: AssessmentRow.table_name,
                                  assertions: RecordingExample::Row.table_name)
  end

  before do
    allow(Pglpg::Knowledge::Host).to receive(:new).and_wrap_original do |create, **args|
      create.call(**args, assessments: store)
    end
    allow(host).to receive(:respond_to?).and_call_original
    allow(host).to receive(:respond_to?).with(:assess_assertion?).and_return(true)
    allow(host).to receive(:assess_assertion?) { |context:, **| context.viewer.writer }
    allow(host).to receive(:allowed_ids).and_wrap_original do |check, **args|
      args[:kind] == :assessments ? args[:ids] : check.call(**args)
    end
  end

  def assess(assertion, status, reviewer: session)
    reviewer.assess_assertion(assertion_id: assertion.assertion_id, status:, reason: "Source review")
  end

  it "records a request for evidence separately from a question resolution" do
    item = record(stance: :supports)
    request = assess(item, :request_evidence)
    expect(reader.assertion_assessment(item.assertion_id)).to eq(request)
    expect(reader.confirmed_assertions([item.assertion_id])).to be_empty
  end

  it "keeps the last verdict while evidence requests open and close" do
    item = record(stance: :supports)
    ids = [item.assertion_id]
    assess(item, :confirmed)
    %i[request_evidence unverified].each do |status|
      assessment = assess(item, status)
      expect(reader.assertion_assessment(item.assertion_id)).to eq(assessment)
      expect(reader.confirmed_assertions(ids).keys).to eq(ids)
    end
    assess(item, :rejected)
    assess(item, :request_evidence)
    expect(reader.confirmed_assertions(ids)).to be_empty
  end

  it "keeps append-only assessment history and returns confirmed assertions independently" do
    first = record(stance: :supports)
    second = record(source_revision: add_card("second"), stance: :supports)
    unreviewed = record(source_revision: add_card("third"), stance: :supports)

    accepted = assess(first, :confirmed)
    supported = assess(second, :confirmed)
    rejected = assess(first, :rejected)

    expect(accepted).to be_a(Pglpg::Knowledge::Assessment)
    expect(accepted).to have_attributes(assertion_id: first.assertion_id, status: :confirmed,
                                        actor_id: "editor", reason: "Source review")
    expect(reader.assessments_for(first.assertion_id)).to eq([accepted, rejected])
    expect(reader.assessments_for_many([first.assertion_id, second.assertion_id, unreviewed.assertion_id])).to eq(
      first.assertion_id => [accepted, rejected], second.assertion_id => [supported]
    )
    expect(reader.assertion_assessment(first.assertion_id)).to eq(rejected)
    expect(reader.confirmed_assertions([first.assertion_id, second.assertion_id, unreviewed.assertion_id])).to(
      eq(second.assertion_id => second)
    )
    pair = reader.confirmed_assertion_claims([first.assertion_id, second.assertion_id]).fetch(second.assertion_id)
    expect(pair.first).to eq(second)
    expect(pair.last.ref).to eq(second.claim)
    expect(events.where(action: "assertion_assessed").count).to eq(3)
    expect do
      db.transaction(requires_new: true) { AssessmentRow.find(accepted.id.value).update!(status: "rejected") }
    end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
  end

  it "filters refuting and rejected assertions from current support and updates the question revision" do
    first = record
    independent = record(source_revision: add_card("independent"), stance: :supports)
    refuting = record(source_revision: add_card("refuting"), stance: :refutes)
    initial = session.questions.to_a.first
    row = QuestionExample::Question.find(initial.id.value)
    lock_version = row.lock_version

    expect(initial.candidates.first.assertion_ids).to eq([first.assertion_id, independent.assertion_id])
    expect(initial.counts.reports).to eq(2)
    expect(initial.candidates.first.refutation_ids).to eq([refuting.assertion_id])
    expect(initial.candidates.first.observation_ids).to contain_exactly(first.assertion_id, independent.assertion_id, refuting.assertion_id)
    assess(first, :rejected)
    assess(refuting, :confirmed)

    current = session.questions.find(initial.id)
    expect(current.candidates.first.assertion_ids).to eq([independent.assertion_id])
    expect(current.counts.reports).to eq(1)
    expect(row.reload.lock_version).to eq(lock_version + 2)
    expect(session.assertion(refuting.assertion_id)).to eq(refuting)
    expect(session.confirmed_assertions([refuting.assertion_id])).to be_empty

    assess(first, :supported)
    expect(session.questions.find(initial.id).candidates.first.assertion_ids).to eq(
      [first.assertion_id, independent.assertion_id]
    )
  end

  it "scopes history to visible assertions and checks reviewer permissions" do
    restricted = record(source_revision: add_card("restricted", level: 2))
    visible = record
    assess(restricted, :confirmed)

    expect(reader.assessments_for(restricted.assertion_id)).to be_empty
    expect(reader.assessments_for_many([restricted.assertion_id, visible.assertion_id])).to be_empty
    expect(reader.assertion_assessment(restricted.assertion_id)).to be_nil
    expect(reader.confirmed_assertions([restricted.assertion_id])).to be_empty
    expect { assess(visible, :rejected, reviewer: reader) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(AssessmentRow.count).to eq(1)
  end

  it "rolls back an assessment and its question revision when audit fails" do
    assertion = record
    question = session.questions.to_a.first
    row = QuestionExample::Question.find(question.id.value)
    lock_version = row.lock_version
    allow(host).to receive(:append).and_raise("audit failed")

    expect { assess(assertion, :rejected) }.to raise_error("audit failed")
    expect(AssessmentRow.count).to be_zero
    expect(row.reload.lock_version).to eq(lock_version)
    expect(session.questions.find(question.id)).to eq(question)
  end
end
