# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../examples/views"
require_relative "support/retirement_host"

RSpec.describe "Review after retirement" do
  let(:db) { ViewExample::Database }
  let(:knowledge) { Pglpg::Knowledge }
  let(:fixture) { ViewExample::Fixture.new }
  let(:library) { fixture.library }
  let(:registry) { ViewExample::Review }
  let(:property) { :played_at }
  let(:actor) { "editor" }
  let(:old) { report("original", initial) }
  let(:initial) { fixture.venue("North Hall") }
  let(:corrected) { fixture.venue("South Hall") }
  let(:selected) { fixture.support(old, "old-book", page: 2) }
  let(:first) { fixture.accept(selected) }
  let(:id) { first.question_id }
  let(:request) do
    fixture.session.resolve(question_id: id, token: fixture.session.review(id).token,
                            action: :request_evidence, reason: "Find the signed register")
  end
  let(:correction) { report("new", corrected) }
  let(:support) { fixture.support(correction, "new-book", page: 3) }
  let(:session) { bind(actor) }
  let(:views) { session.views(question_id: id) }
  let(:queue) do
    entries = Class.new(db) { self.table_name = "review_queue" }
    knowledge::PostgresQueue.new(entries:, audience: ->(**) { "staff-#{library.revision}" })
  end
  let(:indexed) { bind(actor, queue:) }
  let(:review) { session.review_after_retirement(id) }
  let(:submission) do
    { question_id: id, token: review.token, action: :replace, claims: [correction.claim],
      citation_ids: [support.id], reason: "Signed register, page 3" }
  end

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

  def bind(name, **options)
    ctx = ViewExample::Graph.for(viewer: ReferenceExample::Viewer.new(name, 3, true))
    library.actors.register(ctx)
    library.bind(ctx, registry:, **options)
  end

  def report(key, value)
    qualifiers = property == :injury_count ? { team: fixture.team, period: "first half" } : {}
    fixture.report(key, property:, value:, qualifiers:)
  end

  def retire
    library.retired << old.source_revision
    fixture.session.reproject(old.assertion_id)
  end

  def prepare
    request
    support
    retire
  end

  def hide(kind, value)
    allow(library).to receive(:allowed_ids).and_wrap_original do |method, **args|
      visible = method.call(**args)
      args[:kind] == kind ? visible - [value] : visible
    end
  end

  def totals
    row = CitationExample::Question.find(id.value)
    [row.lock_version, row.latest_resolution_id, row.effective_acceptance_id, DecisionExample::Resolution.count,
     DecisionExample::Considered.count, DecisionExample::Selection.count, CitationExample::Event.count,
     fixture.context.match.node(:node, :Resolution).count]
  end

  it "is disabled without host opt-in" do
    prepare
    expect(review).to be_nil
    expect { session.resolve_after_retirement(question_id: id, token: "untrusted", action: :replace,
                                               claims: [correction.claim], citation_ids: [support.id], reason: "New") }
      .to raise_error(knowledge::AccessDenied)
  end

  context "with delegated review" do
    before { library.extend(RetirementHost) }

    shared_examples "a correction" do
      it "separates the request, historical acceptance and current support, then appends one decision" do
        prepare
        expect(session.review(id).effective).to be_nil
        expect(review.current.accepted).to be_empty
        expect(review.current.candidates.flat_map(&:citations)).to eq([support])
        expect(review.latest.decision).to eq(request)
        expect(review.previous.decision).to eq(first)
        expect(review.previous.accepted.first.citations).to eq([selected])
        indexed.refresh_queue!
        expect(indexed.questions.pending.ids).to eq([id])
        result = session.resolve_after_retirement(**submission)
        expect(result.actor_id).to eq(actor)
        expect(result.reason).to eq(submission[:reason])
        expect(result.considered).to eq(correction.assertion_id => correction.claim)
        expect(result.citation_ids).to eq([support.id])
        expect(session.review(id).effective).to eq(result)
        expect(session.review_after_retirement(id)).to be_nil
        expect(views.accepted(as_of: first.decided_at).first.citations).to eq([selected])
        expect(views.history.map(&:decision)).to eq([first, request, result])
        expect(views.accepted.first.claim).to eq(correction.claim)
        2.times do
          expect(indexed.questions.reviewed.ids).to eq([id])
          expect(indexed.questions.find(id)).to eq(session.questions.find(id))
          indexed.refresh_queue!
        end
        receipt = CitationExample::Event.find_by!(action: "retirement")
        expect(JSON.parse(receipt.record_id)).to include(
          "id" => result.id.value, "latest_id" => request.id.value, "effective_id" => first.id.value,
          "support" => [hash_including("citation_id" => selected.id.value, "source_revision" => old.source_revision)]
        )
        before = totals
        expect { session.resolve_after_retirement(**submission) }.to raise_error(knowledge::StaleReview)
        expect(totals).to eq(before)
        hide(:resolutions, result.id)
        library.revision += 1
        expect(views.accepted).to be_empty
        expect(indexed.questions.reviewed.ids).to be_empty
        expect(session.review_after_retirement(id)).to be_nil
      end

      it "can reaffirm only with deliberately selected current evidence and a reason" do
        first
        alternative = fixture.support(report("agrees", initial), "independent")
        retire
        args = { question_id: id, token: review.token, claims: [old.claim], citation_ids: [alternative.id],
                 action: :reaffirm, reason: "Independent signed register" }
        expect { session.resolve_after_retirement(**args.merge(reason: " ")) }.to raise_error(knowledge::InvalidDecision)
        expect { session.resolve_after_retirement(**args.merge(action: :replace)) }.to raise_error(knowledge::InvalidDecision)
        renewed = session.resolve_after_retirement(**args)
        expect(renewed.action).to eq(:reaffirm)
        expect(renewed.citation_ids).to eq([alternative.id])
        expect(views.accepted.first.resolution).to eq(renewed)
      end

      it "never uses a visible predecessor when an actual replacement is hidden" do
        request
        later = fixture.accept(support, action: :replace, reason: "Later review")
        retire
        hide(:resolutions, later.id)
        expect(views.history.map(&:decision)).to eq([first, request])
        expect(session.review(id).effective).to be_nil
        expect(review).to be_nil
      end

      %i[actor assertion citation request acceptance provenance source material altered_material
         current_citation current_provenance current_material reviewer delegate scope].each do |loss|
        it "withholds the review and refuses an open form after losing #{loss}" do
          prepare
          args = submission
          observer = session
          case loss
          when :actor then hide(:actors, first.actor_id)
          when :assertion then hide(:assertions, old.assertion_id)
          when :citation then hide(:citations, selected.id)
          when :request then hide(:resolutions, request.id)
          when :acceptance then hide(:resolutions, first.id)
          when :current_citation then hide(:citations, support.id)
          when :source then library.sources.delete(old.source_revision)
          when :material then library.versions.delete("old-book")
          when :current_material then library.versions.delete("new-book")
          when :altered_material then library.versions["old-book"] = library.versions.fetch("old-book").with(blob_id: "other")
          when :reviewer then allow(library).to receive(:review?).and_return(false)
          when :delegate then allow(library).to receive(:review_after_retirement?).and_return(false)
          when :scope then allow(library).to receive(:retirement_scope?).and_return(nil)
          when :provenance, :current_provenance
            missing = loss == :provenance ? old : correction
            allow(library).to receive(:report_provenance).and_wrap_original do |method, **params|
              method.call(**params).except(missing.assertion_id)
            end
            # The question adapter captures the host method on bind.
            observer = bind(actor)
          end
          before = totals
          expect(observer.review_after_retirement(id)).to be_nil
          expect { observer.resolve_after_retirement(**args) }.to raise_error(knowledge::AccessDenied)
          expect(totals).to eq(before)
        end
      end

      it "denies both ordinary and special write permission failures" do
        prepare
        observer = bind("observer")
        args = submission.merge(token: observer.review_after_retirement(id).token)
        expect { observer.resolve_after_retirement(**args) }.to raise_error(knowledge::AccessDenied)
        allow(library).to receive(:resolve?).and_return(false)
        expect { session.resolve_after_retirement(**submission) }.to raise_error(knowledge::AccessDenied)
      end

      it "does not trust an old visible pointer pair if the event log has advanced" do
        prepare
        session.resolve_after_retirement(**submission)
        CitationExample::Question.where(id: id.value).update_all(latest_resolution_id: request.id.value,
                                                                effective_acceptance_id: first.id.value)
        expect(session.review_after_retirement(id)).to be_nil
      end

      it "keeps revocation and active decisions out of retirement review" do
        request
        support
        expect(session.review_after_retirement(id)).to be_nil
        fixture.session.resolve(question_id: id, token: fixture.session.review(id).token, action: :revoke)
        retire
        expect(session.review_after_retirement(id)).to be_nil
      end

      it "requires every selected supporting supplier to have retired" do
        independent = fixture.support(report("agrees", initial), "independent")
        key = selected.question_id
        fixture.session.resolve(question_id: key, token: fixture.session.review(key).token,
                                action: :accept, claims: [old.claim], citation_ids: [selected.id, independent.id])
        support
        retire
        expect(session.review_after_retirement(key)).to be_nil
      end

      it "does not treat a hidden supplier or unknown status as an authoritative retirement" do
        prepare
        allow(library.retired).to receive(:include?).and_call_original
        allow(library.retired).to receive(:include?).with(old.source_revision).and_return(false)
        expect(session.review_after_retirement(id)).to be_nil
        allow(library.retired).to receive(:include?).with(old.source_revision).and_raise(knowledge::AdapterError)
        expect(session.review_after_retirement(id)).to be_nil
      end

    end

    it "requires current explicit support even when ordinary acceptance rules are permissive" do
      request
      contrary = fixture.support(correction, "contrary", stance: :contradicts)
      retire
      permissive = knowledge.define(vocabulary: TournamentExample::Vocabulary) { single :played_at }
      by = bind(actor, registry: permissive)
      expect(by.review_after_retirement(id)).to be_nil
      support
      args = submission.merge(token: by.review_after_retirement(id).token)
      [[], [contrary.id], [support.id, contrary.id]].each do |ids|
        expect { by.resolve_after_retirement(**args.merge(citation_ids: ids)) }.to raise_error(knowledge::InvalidDecision)
      end
      expect { by.resolve_after_retirement(**args.merge(citation_ids: [selected.id])) }
        .to raise_error(knowledge::AccessDenied)
    end

    it "refuses multi-value policies" do
      prepare
      multi = knowledge.define(vocabulary: TournamentExample::Vocabulary) { multiple :played_at }
      expect(bind(actor, registry: multi).review_after_retirement(id)).to be_nil
    end

    it "refuses an originally uncited decision even with an eligible current candidate" do
      permissive = knowledge.define(vocabulary: TournamentExample::Vocabulary) { single :played_at }
      by = bind(actor, registry: permissive)
      key = selected.question_id
      by.resolve(question_id: key, token: by.review(key).token, action: :accept, claims: [old.claim])
      support
      retire
      expect(by.review_after_retirement(key)).to be_nil
    end

    it "rejects a different claim's evidence and invalid actions with no durable side effects" do
      prepare
      rival = fixture.support(report("third", fixture.venue("East Hall")), "third-book")
      before = totals
      [{ action: :reaffirm }, { action: :accept }, { action: :dispute }, { reason: "" }, { claims: [] },
       { claims: [support.claim, rival.claim] }, { citation_ids: [support.id, rival.id] },
       { citation_ids: [rival.id] }, { citation_ids: [support.id, support.id] }].each do |change|
        expect { session.resolve_after_retirement(**submission.merge(change)) }.to raise_error(knowledge::InvalidDecision)
      end
      expect(totals).to eq(before)
    end

    it "binds the form to the purpose, operator, host revision and current inputs" do
      prepare
      args = submission
      ordinary = session.review(id)
      expect { session.resolve(**args) }.to raise_error(knowledge::StaleReview)
      expect { session.resolve_after_retirement(**args.merge(token: ordinary.token)) }.to raise_error(knowledge::StaleReview)
      expect { bind("another").resolve_after_retirement(**args) }.to raise_error(knowledge::StaleReview)
      library.revision += 1
      expect { session.resolve_after_retirement(**args) }.to raise_error(knowledge::StaleReview)
      fresh = args.merge(token: session.review_after_retirement(id).token)
      report("late", corrected)
      expect { session.resolve_after_retirement(**fresh) }.to raise_error(knowledge::StaleReview)
    end

    it "rechecks eligibility after the host authorizes a correction" do
      prepare
      args = submission
      allow(library).to receive(:resolve_after_retirement?) do
        library.versions.delete("old-book")
        true
      end
      before = totals
      expect { session.resolve_after_retirement(**args) }.to raise_error(knowledge::AccessDenied)
      expect(totals).to eq(before)
    end

    it "rechecks both write grants after the policy callbacks" do
      prepare
      args = submission
      allow(library).to receive(:resolve_after_retirement?) do
        allow(library).to receive(:resolve?).and_return(false)
        true
      end
      before = totals
      expect { session.resolve_after_retirement(**args) }.to raise_error(knowledge::AccessDenied)
      expect(totals).to eq(before)
    end

    it "binds the snapshot to changes in an uncited historical input's status" do
      extra = report("extra", initial)
      prepare
      args = submission
      library.retired << extra.source_revision
      expect { session.resolve_after_retirement(**args) }.to raise_error(knowledge::StaleReview)
    end

    it "rolls back the entire graph, pointers and audit if the retirement record is not acknowledged" do
      prepare
      before = totals
      library.audit_result = false
      expect { session.resolve_after_retirement(**submission) }.to raise_error(knowledge::AdapterError, /audit/)
      expect(totals).to eq(before)
      expect(session.review_after_retirement(id).token).to eq(review.token)
    end

    context "for an entity" do
      include_examples "a correction"
    end

    context "for a scoped quantity" do
      let(:property) { :injury_count }
      let(:initial) { 5 }
      let(:corrected) { 3 }
      include_examples "a correction"

      it "never accepts another period's support" do
        prepare
        unrelated = fixture.report("other-period", property:, value: corrected,
                                   qualifiers: { team: fixture.team, period: "second half" })
        other = fixture.support(unrelated, "other-book")
        expect(other.question_id).not_to eq(id)
        expect { session.resolve_after_retirement(**submission.merge(citation_ids: [other.id])) }
          .to raise_error(knowledge::AccessDenied)
      end

      it "withholds the form when no cited alternative passes the acceptance policy" do
        prepare
        restricted = knowledge.define(vocabulary: TournamentExample::Vocabulary) do
          single :injury_count do
            constraint :maximum, 2, on: :acceptance
          end
        end
        expect(bind(actor, registry: restricted).review_after_retirement(id)).to be_nil
      end
    end
  end
end
