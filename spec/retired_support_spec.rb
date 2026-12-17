# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../examples/views"

RSpec.describe "Review after a source revision retires" do
  let(:db) { ViewExample::Database }
  let(:knowledge) { Pglpg::Knowledge }
  let(:fixture) { ViewExample::Fixture.new }
  let(:library) { fixture.library }
  let(:reviewer) do
    viewer = ReferenceExample::Viewer.new("second-reviewer", 3, true)
    ViewExample::Graph.for(viewer:).tap { |context| library.actors.register(context) }
  end
  let(:session) { library.bind(reviewer, registry: ViewExample::Review) }
  let(:indexed) do
    entries = Class.new(db) { self.table_name = "review_queue" }
    queue = knowledge::PostgresQueue.new(entries:, audience: ->(**) { "staff-#{library.revision}" })
    library.bind(reviewer, registry: ViewExample::Review, queue:)
  end
  let(:withheld) { Set.new }
  let(:original) { report("first", initial_value) }
  let(:selected) { fixture.support(original, "register-1", page: 2) }
  let(:id) { selected.question_id }
  let(:views) { session.views(question_id: id) }
  let(:correction) { report("second", corrected_value) }
  let(:support) { fixture.support(correction, "register-2", page: 3) }
  let(:agreement) { report("independent", initial_value) }

  around do |example|
    url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"]
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" if url.to_s.empty?
    db.establish_connection(url)
    db.transaction do
      DecisionExample.create!(graph: ViewExample::Graph)
      knowledge::PostgresQueue.create_table!(db.lease_connection, table: :review_queue, questions: :library_questions)
      example.run
      raise ActiveRecord::Rollback
    end
  ensure
    db.remove_connection if db.connected?
  end

  before do
    allow(library).to receive(:refresh_queue?).and_return(true)
    allow(library).to receive(:report_provenance).and_wrap_original do |method, **args|
      method.call(**args).except(*withheld)
    end
    @first = fixture.accept(selected)
    indexed.refresh_queue!
  end

  def report(key, value)
    qualifiers = property == :injury_count ? { team: fixture.team, period: "first half" } : {}
    fixture.report(key, property:, value:, qualifiers:)
  end

  def retire(item)
    library.retired << item.source_revision
    session.reproject(item.assertion_id)
  end

  def submission(citation, action = :replace)
    { question_id: id, token: session.review(id).token, action:, reason: "Verified the revised register",
      claims: [citation.claim], citation_ids: [citation.id] }
  end

  def expect_current(decision, pending:)
    live = session.review(id)
    expect(live.effective).to eq(decision)
    expect(live.question.pending?).to eq(pending)
    expect(views.accepted.map(&:resolution)).to eq([decision].compact)
    expect(session.questions.find(id)).to eq(live.question)
    2.times do |pass|
      indexed.refresh_queue! if pass.positive?
      expect(indexed.questions.to_a).to eq([live.question])
      expect(indexed.questions.pending.ids).to eq(pending ? [id] : [])
      expect(indexed.questions.reviewed.ids).to eq(pending ? [] : [id])
    end
  end

  def expect_refusal
    request = submission(support)
    before = views.history
    expect_current(nil, pending: true)
    [:replace, :accept].each do |action|
      expect { session.resolve(**request.merge(action:)) }.to raise_error(knowledge::AccessDenied)
    end
    expect { session.resolve(question_id: id, token: request[:token], action: :revoke) }
      .to raise_error(knowledge::AccessDenied)
    expect(views.history).to eq(before)
    expect_current(nil, pending: true)
  end

  shared_examples "a single answer" do
    it "allows a cited correction while both inputs are current and preserves it when the old one retires" do
      expect_current(@first, pending: false)
      request = submission(support)
      expect_current(@first, pending: true)
      second = session.resolve(**request)
      expect { session.resolve(**request) }.to raise_error(knowledge::StaleReview)
      expect(second.actor_id).to eq("second-reviewer")
      expect(second.considered).to eq(original.assertion_id => original.claim, correction.assertion_id => correction.claim)
      expect(second.citation_ids).to eq([support.id])
      retire(original)
      expect_current(second, pending: false)
      expect(views.history.map(&:decision)).to eq([@first, second])
      earlier = views.accepted(as_of: @first.decided_at).fetch(0)
      expect(earlier.resolution.actor_id).to eq("curator")
      expect(earlier.assertions).to eq([original])
      expect(earlier.citations).to eq([selected])
      expect(views.accepted(as_of: second.decided_at).first.citations).to eq([support])
    end

    it "preserves the original decision in history but refuses a write after its only input retires" do
      request = submission(support)
      retire(original)
      expect { session.resolve(**request) }.to raise_error(knowledge::StaleReview)
      expect(views.candidates.map(&:claim)).to eq([correction.claim])
      expect(views.accepted(as_of: @first.decided_at).first.resolution).to eq(@first)
      expect(views.history.map(&:decision)).to eq([@first])
      expect_refusal
    end

    it "never substitutes an agreeing citation the original reviewer did not select" do
      alternative = fixture.support(agreement, "other-register")
      support
      retire(original)
      expect(session.review(id).citations.map(&:id)).to contain_exactly(alternative.id, support.id)
      expect(views.history.first.accepted.first.citations).to eq([selected])
      expect_refusal
    end

    it "can reaffirm from independent, current evidence before retirement and then replace" do
      other = fixture.support(agreement, "other-register")
      renewed = session.resolve(**submission(other, :reaffirm))
      retire(original)
      expect_current(renewed, pending: false)
      second = session.resolve(**submission(support))
      expect(second.considered).to eq(agreement.assertion_id => agreement.claim, correction.assertion_id => correction.claim)
      expect_current(second, pending: false)
      expect(views.history.map(&:decision)).to eq([@first, renewed, second])
    end

    [:current, :retired].each do |status|
      it "withholds the replacement if provenance for a #{status} input it considered becomes unavailable" do
        extra = agreement
        second = session.resolve(**submission(support))
        expect(second.assertion_ids).to include(extra.assertion_id)
        retire(extra) if status == :retired
        expect_current(second, pending: false)

        withheld << extra.assertion_id
        library.revision += 1
        expect(views.history.map(&:decision)).to eq([@first])
        expect(views.accepted(as_of: second.decided_at)).to be_empty
        expect(session.resolutions_for(id)).to eq([@first])
        expect_refusal

        withheld.clear
        library.revision += 1
        expect_current(second, pending: false)
        expect(views.history.map(&:decision)).to eq([@first, second])
      end
    end

    %i[permission citation missing_version changed_version missing_source].each do |loss|
      it "does not restore a former acceptance after #{loss} prevents verification" do
        second = session.resolve(**submission(support))
        expect_current(second, pending: false)
        case loss
        when :permission, :citation
          kind, hidden = loss == :permission ? [:resolutions, second.id] : [:citations, support.id]
          allow(library).to receive(:allowed_ids).and_wrap_original do |method, **args|
            granted = method.call(**args)
            args[:kind] == kind ? granted - [hidden] : granted
          end
        when :missing_version then library.versions.delete("register-2")
        when :changed_version then library.versions["register-2"] = library.versions.fetch("register-2").with(blob_id: "changed")
        when :missing_source then library.sources.delete(correction.source_revision)
        end
        library.revision += 1
        expect(views.history.map(&:decision)).to eq([@first])
        expect(views.accepted(as_of: second.decided_at)).to be_empty
        expect_refusal
      end
    end
  end

  context "an entity" do
    let(:property) { :played_at }
    let(:initial_value) { fixture.venue("North Hall") }
    let(:corrected_value) { fixture.venue("South Hall") }
    include_examples "a single answer"
  end

  context "a scoped quantity" do
    let(:property) { :injury_count }
    let(:initial_value) { 5 }
    let(:corrected_value) { 3 }
    include_examples "a single answer"
  end
end
