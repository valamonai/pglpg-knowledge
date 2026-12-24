# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../examples/decisions"
require_relative "support/retirement_host"

RSpec.describe Pglpg::Knowledge::PostgresResolutions do
  before(:context) do
    url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"]
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" if url.to_s.empty?
    DecisionExample::Database.establish_connection(url)
  end

  after(:context) do
    DecisionExample::Database.remove_connection if DecisionExample::Database.connected?
  end

  around do |example|
    if example.metadata[:concurrent]
      db.transaction { DecisionExample.create! }
      begin
        example.run
      ensure
        db.transaction do
          [selections, considered, rows, CitationExample::Attribution, events, CitationExample::Contribution,
           CitationExample::Membership, questions, CitationExample::Assertion, ReferenceExample::Event,
           ReferenceExample::Passage, ReferenceExample::Pin].each { |model| db.lease_connection.drop_table(model.table_name) }
          %w[resolutions considered selections attributions assertions passages pins].each do |name|
            db.lease_connection.execute("DROP FUNCTION library_#{name}_immutable()")
          end
          db.lease_connection.execute("DROP FUNCTION library_resolutions_sealed()")
          graph.storage.drop!
        end
      end
    else
      db.transaction do
        DecisionExample.create!
        example.run
        raise ActiveRecord::Rollback
      end
    end
  end

  let(:graph) { DecisionExample::Graph }
  let(:db) { DecisionExample::Database }
  let(:rows) { DecisionExample::Resolution }
  let(:considered) { DecisionExample::Considered }
  let(:selections) { DecisionExample::Selection }
  let(:questions) { CitationExample::Question }
  let(:events) { CitationExample::Event }
  let(:knowledge) { Pglpg::Knowledge }
  let(:library) { DecisionExample::Library.new }
  let(:context) { viewer("curator") }
  let(:session) { bind(context) }
  let(:art) { context.insert_node(:Artwork) }
  let(:book) do
    library.register(context, id: "catalogue", source: context.insert_node(:Document), kind: :file, blob_id: "scan-1")
  end
  let(:first) { report("a", material: book) }
  let(:second) { report("b") }
  let(:id) do
    first
    session.questions.for_subject(art).to_a.fetch(0).id
  end
  let(:passage) { session.locate(material: book, selector: knowledge::Selector.page(1)) }
  let(:support) { cite(first) }
  let(:other) { cite(second) }

  def viewer(name, level = 3, writer = true)
    graph.for(viewer: ReferenceExample::Viewer.new(name, level, writer))
  end

  def bind(ctx)
    library.actors.register(ctx)
    library.bind(ctx)
  end

  def report(key, **options) = CitationExample.report(context, library, session, art, key, **options)
  def current = session.review(id)
  def question = session.questions.find(id)
  def stored = questions.find(id.value)

  def cite(item, stance: :supports)
    session.cite(question_id: id, claim: item.claim, reference_id: passage.id, supplied_by: first.assertion_id, stance:)
  end

  def decide(action, claims: [], ids: [], reason: nil, by: session, token: nil)
    by.resolve(question_id: id, token: token || by.review(id).token, action:, claims:, citation_ids: ids, reason:)
  end

  def accept = decide(:accept, claims: [first.claim], ids: [support.id])
  def replace = decide(:replace, claims: [second.claim], ids: [other.id], reason: "Later inventory sheet")
  def pointers = stored.attributes.values_at("latest_resolution_id", "effective_acceptance_id")
  def totals
    [rows.count, considered.count, selections.count, graph_count(:Resolution), graph_count(:ReviewQuestion),
     events.where(action: "resolution_recorded").count, stored.lock_version]
  end

  def graph_count(type) = context.match.node(:node, type).count
  def targets(ref, type) = context.match.node(:r, ref:).out(type, :n).return(:n).to_a.map { |r| r.fetch(:n).ref }

  it "reopens for a refutation and pins it without accepting it as support" do
    def library.record_observation?(...) = record?(...)
    accept
    expect(current.single_acceptance_material).to eq(book)
    source = context.insert_node(:SourceRevision)
    library.sources["challenge"] = CitationExample::Source.new(source, 1)
    objection = session.record(statement: first.statement, source_revision: "challenge", fields: %w[gallery],
                               stance: :refutes, mapping: "location/v1", activity: "import", extractor: "inventory/v1")
    expect(question).to be_pending
    expect(current.single_acceptance_material).to be_nil
    expect(question.candidates.first.assertion_ids).to eq([first.assertion_id])
    result = decide(:reaffirm, claims: [first.claim], ids: [support.id], reason: "Verified catalogue")
    expect(result.assertion_ids).to contain_exactly(first.assertion_id, objection.assertion_id)
    expect(considered.find_by!(assertion_id: objection.assertion_id.value).accepted).to be(false)
    expect(question).not_to be_pending
  end

  it "pins the full considered set separately from the selected supporting citations" do
    support
    other
    initial = current
    before = stored.lock_version
    result = accept
    expect(result.id).to be_a(knowledge::ResolutionId)
    expect(result.claims).to eq([first.claim])
    expect(result.considered).to eq(first.assertion_id => first.claim, second.assertion_id => second.claim)
    expect(result.citation_ids).to eq([support.id])
    expect(result.actor_id).to eq("curator")
    expect(result.created_at).to be_frozen
    expect(result.claims).to be_frozen
    expect(result.considered).to be_frozen
    expect(pointers).to eq([result.id.value, result.id.value])
    expect(totals).to eq([1, 2, 1, 1, 1, 1, before + 1])
    expect(targets(result.ref, :ACCEPTS)).to eq([first.claim])
    expect(targets(result.ref, :USES_CITATION)).to eq([support.ref])
    expect(current.latest).to eq(result)
    expect(current.effective).to eq(result)
    expect(current.token).not_to eq(initial.token)
    expect(question.effective_acceptance).to eq([first.claim])
    expect(session.questions.pending.count).to eq(0)
    expect(session.questions.pending.to_a).to be_empty
    expect(session.resolutions_for(id)).to eq([result])
  end

  it "rejects direct acceptance without exact support, forged selections or allowed cardinality" do
    contrary = cite(first, stance: :contradicts)
    other
    before = totals
    [[], [contrary.id], [other.id]].each do |ids|
      expect { decide(:accept, claims: [first.claim], ids:) }.to raise_error(knowledge::InvalidDecision, /citation_required/)
    end
    expect do
      decide(:accept, claims: [second.claim], ids: [other.id, knowledge::CitationId.new(SecureRandom.uuid)])
    end.to raise_error(knowledge::AccessDenied)
    expect { decide(:accept, claims: [art], ids: [other.id]) }.to raise_error(knowledge::AccessDenied)
    expect { decide(:accept, claims: [second.claim], ids: [passage.id]) }.to raise_error(knowledge::InvalidDecision)
    expect { decide(:accept, claims: [first.claim, second.claim], ids: [other.id]) }.to raise_error(knowledge::InvalidDecision)
    expect { decide(:dispute, claims: [second.claim]) }.to raise_error(knowledge::InvalidDecision)
    expect(totals).to eq(before)
    expect(pointers).to eq([nil, nil])
  end

  it "keeps evidence in selection order with an immutable excerpt and the original source version", :concurrent do
    second_passage = session.locate(material: book, selector: knowledge::Selector.page(2))
    extra = session.cite(question_id: id, claim: first.claim, reference_id: second_passage.id,
                         supplied_by: first.assertion_id, stance: :supports)
    ordered = [support, extra].sort_by { |citation| citation.id.value }.reverse
    excerpt = +"Stored in the North Hall."
    evidence = [knowledge::EvidenceSelection.new(citation_id: ordered.first.id, excerpt:),
                knowledge::EvidenceSelection.new(citation_id: ordered.last.id)]
    excerpt.replace("Updated after selection")
    result = session.resolve(question_id: id, token: current.token, action: :accept, claims: [first.claim], evidence:)

    expect(result.citation_ids).to eq(ordered.map(&:id))
    expect(result.evidence.map(&:citation)).to eq(ordered)
    expect(result.evidence.map(&:excerpt)).to eq(["Stored in the North Hall.", nil])
    expect(result.evidence).to be_frozen
    expect(result.evidence.first.excerpt).to be_frozen
    expect(result.evidence.first.citation.source_revision).to eq(first.source_revision)
    expect(result.evidence.first.citation.reference.material).to eq(book)
    expect(session.resolutions_for(id)).to eq([result])
    views = session.views(question_id: id)
    expect(views.accepted.first.citations).to eq(ordered)
    expect(views.accepted(as_of: result.decided_at).first.citations).to eq(ordered)
    expect(session.accepted_facts(question_ids: [id]).facts.first.citations).to eq(ordered)
    expect do
      db.transaction(requires_new: true) { selections.update_all(excerpt: "Changed") }
    end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
  end

  it "rejects duplicate evidence and competing selection forms" do
    selection = knowledge::EvidenceSelection.new(citation_id: support.id)
    args = { question_id: id, token: current.token, action: :accept, claims: [first.claim] }
    duplicate = selection.with(excerpt: "Another excerpt from the same passage")
    expect { session.resolve(**args, evidence: [selection, duplicate]) }.to raise_error(knowledge::InvalidDecision)
    expect do
      session.resolve(**args, citation_ids: [support.id], evidence: [selection])
    end.to raise_error(knowledge::InvalidDecision)
    expect(rows.count).to eq(0)
  end

  it "retains the standing answer across a new disagreement, a request and a dispute" do
    accepted = accept
    second
    expect(current.question).to be_pending
    expect(question).to be_pending
    expect(question.effective_acceptance).to eq([first.claim])
    expect(session.questions.pending.count).to eq(1)
    expect { decide(:request_evidence, reason: "  ") }.to raise_error(knowledge::InvalidDecision)
    request = decide(:request_evidence, reason: "  Locate the loan register  ")
    expect(request.reason).to eq("Locate the loan register")
    expect(request.citation_ids).to be_empty
    expect(targets(request.ref, :ACCEPTS)).to be_empty
    expect(pointers).to eq([request.id.value, accepted.id.value])
    dispute = decide(:dispute)
    expect(dispute.citation_ids).to be_empty
    expect(current.latest).to eq(dispute)
    expect(current.effective).to eq(accepted)
    expect(question.effective_acceptance).to eq([first.claim])
    expect(session.resolutions_for(id)).to eq([accepted, request, dispute])
    strict = library.bind(context, dispute_reason: true)
    expect { decide(:dispute, by: strict) }.to raise_error(knowledge::InvalidDecision, /reason/)
    expect(decide(:dispute, by: strict, reason: "Conflicting records").action).to eq(:dispute)
  end

  it "requires fresh supporting selections on reaffirmation and replacement and a reason for changes" do
    accepted = accept
    expect { accept }.to raise_error(knowledge::InvalidDecision)
    expect { decide(:reaffirm, claims: [first.claim]) }.to raise_error(knowledge::InvalidDecision)
    reaffirmed = decide(:reaffirm, claims: [first.claim], ids: [support.id])
    expect(current.effective).to eq(reaffirmed)
    expect do
      decide(:replace, claims: [second.claim], ids: [other.id])
    end.to raise_error(knowledge::InvalidDecision, /reason/)
    expect do
      decide(:replace, claims: [second.claim], ids: [support.id], reason: "Wrong source")
    end.to raise_error(knowledge::InvalidDecision, /citation_required/)
    changed = replace
    expect(pointers).to eq([changed.id.value, changed.id.value])
    expect(question.effective_acceptance).to eq([second.claim])
    revoked = decide(:revoke, reason: "Recall")
    expect(pointers).to eq([revoked.id.value, nil])
    expect(current.effective).to be_nil
    expect(question.effective_acceptance).to be_empty
    expect(question).to be_pending
    expect { decide(:revoke) }.to raise_error(knowledge::InvalidDecision)
    expect(session.resolutions_for(id)).to eq([accepted, reaffirmed, changed, revoked])
  end

  it "reconstructs both pointers in event order without reviving revoked history" do
    original = accept
    request = decide(:request_evidence, reason: "Check")
    stored.update!(latest_resolution_id: nil, effective_acceptance_id: nil)
    expect { accept }.to raise_error(knowledge::AccessDenied)
    expect(session.rebuild_resolutions(id)).to be(true)
    expect(pointers).to eq([request.id.value, original.id.value])
    changed = replace
    stored.update!(effective_acceptance_id: original.id.value)
    session.rebuild_resolutions(id)
    expect(pointers).to eq([changed.id.value, changed.id.value])
    revoked = decide(:revoke)
    stored.update!(latest_resolution_id: changed.id.value, effective_acceptance_id: changed.id.value)
    session.rebuild_resolutions(id)
    expect(pointers).to eq([revoked.id.value, nil])
    expect { session.rebuild_resolutions(id) }.not_to change { stored.lock_version }
    expect(events.where(action: "resolution_pointers_rebuilt").count).to eq(3)
    expect { bind(viewer("another")).rebuild_resolutions(id) }.to raise_error(knowledge::AccessDenied)
  end

  it "requires a valid snapshot from this actor, this question and the current policy" do
    support
    token = current.token
    [nil, "tampered", token.reverse].each do |invalid|
      expect do
        session.resolve(question_id: id, action: :accept, token: invalid, claims: [first.claim], citation_ids: [support.id])
      end.to raise_error(knowledge::StaleReview)
    end
    expect { decide(:dispute, by: bind(viewer("other")), token:) }.to raise_error(knowledge::StaleReview)
    relaxed = library.bind(context, registry: CollectionExample::Review)
    expect { decide(:accept, claims: [first.claim], by: relaxed, token:) }.to raise_error(knowledge::StaleReview)
    library.revision += 1
    expect { decide(:dispute, token:) }.to raise_error(knowledge::StaleReview)
    expect(rows.count).to eq(0)
  end

  it "invalidates snapshots when membership, selected support, material or a previous decision changes" do
    a = current.token
    support
    expect { decide(:dispute, token: a) }.to raise_error(knowledge::StaleReview)
    b = current.token
    second
    expect { decide(:dispute, token: b) }.to raise_error(knowledge::StaleReview)
    c = current.token
    version = stored.lock_version
    library.versions[book.id] = book.with(blob_id: "replacement")
    expect { decide(:accept, claims: [first.claim], ids: [support.id], token: c) }.to raise_error(knowledge::StaleReview)
    expect(stored.lock_version).to eq(version)
    library.versions[book.id] = book
    old = current.token
    accept
    expect { decide(:dispute, token: old) }.to raise_error(knowledge::StaleReview)
    expect(rows.count).to eq(1)
  end

  it "rechecks read and write permissions with an unchanged question version" do
    support
    snapshot = current
    allow(library).to receive(:resolve?).and_return(false)
    expect { decide(:dispute, token: snapshot.token) }.to raise_error(knowledge::AccessDenied)
    allow(library).to receive(:resolve?).and_call_original
    allow(library).to receive(:allowed_ids).and_wrap_original do |method, **args|
      args[:kind] == :citations ? [] : method.call(**args)
    end
    expect { decide(:dispute, token: snapshot.token) }.to raise_error(knowledge::StaleReview)
    expect { accept }.to raise_error(knowledge::AccessDenied)
    expect(rows.count).to eq(0)
  end

  it "prevents a reviewer from using a visible former acceptance when its replacement is restricted" do
    accepted = accept
    changed = replace
    reviewer = bind(viewer("limited"))
    allow(library).to receive(:allowed_ids).and_wrap_original do |method, **args|
      result = method.call(**args)
      args[:kind] == :resolutions && args[:context].viewer.id == "limited" ? result - [changed.id] : result
    end
    expect(reviewer.resolutions_for(id)).to eq([accepted])
    expect(reviewer.questions.find(id).effective_acceptance).to be_empty
    expect(reviewer.review(id).effective).to be_nil
    expect do
      decide(:replace, by: reviewer, claims: [first.claim], ids: [support.id], reason: "Recheck")
    end.to raise_error(knowledge::AccessDenied)
    expect { decide(:accept, by: reviewer, claims: [first.claim], ids: [support.id]) }.to raise_error(knowledge::AccessDenied)
    expect(pointers).to eq([changed.id.value, changed.id.value])
  end

  it "rechecks selected citations when the decision policy changes their visibility" do
    support
    hidden = false
    allow(library).to receive(:allowed_ids).and_wrap_original do |method, **args|
      hidden && args[:kind] == :citations ? [] : method.call(**args)
    end
    allow(library).to receive(:resolve?) do
      hidden = true
      true
    end

    expect { accept }.to raise_error(knowledge::StaleReview)
    expect(rows.count).to eq(0)
    expect(pointers).to eq([nil, nil])
  end

  it "verifies a host-supplied token against the locked review after policy checks" do
    support
    initial = current
    snapshot_token = lambda do |review, observations|
      expect(review).to eq(initial)
      expect(observations.keys).to eq([first.assertion_id])
      expect(observations.fetch(first.assertion_id).first).to eq(first)
      review.token
    end
    result = decide(:accept, claims: [first.claim], ids: [support.id], token: snapshot_token)
    expect(result).to eq(current.effective)

    history_token = lambda do |review, _, history|
      expect(history).to eq(session.views(question_id: id).history)
      expect(history.map(&:decision)).to eq([result])
      review.token
    end
    disputed = decide(:dispute, token: history_token)
    expect(disputed.action).to eq(:dispute)

    allow(library).to receive(:resolve?) do
      library.revision += 1
      true
    end
    expect do
      decide(:dispute, token: ->(review, _) { review.token })
    end.to raise_error(knowledge::StaleReview)
    expect(rows.count).to eq(2)
  end

  it "rolls back audit failures, denied projections and mid-write access changes" do
    support
    before = totals
    allow(library).to receive(:resolve?) do
      library.revision += 1
      true
    end
    expect { accept }.to raise_error(knowledge::StaleReview)
    allow(library).to receive(:resolve?).and_call_original
    allow(ReferenceExample::Policy).to receive(:authorize?).and_wrap_original do |method, request|
      request.type != :USES_CITATION && method.call(request)
    end
    expect { accept }.to raise_error(knowledge::AccessDenied)
    allow(ReferenceExample::Policy).to receive(:authorize?).and_call_original
    allow(library).to receive(:append).and_wrap_original do |method, **args|
      method.call(**args)
      raise "audit failed"
    end
    expect { accept }.to raise_error("audit failed")
    expect(totals).to eq(before)
    expect(pointers).to eq([nil, nil])
  end

  it "protects both original rows and evidence associations against edits and deletes" do
    accept
    [rows, considered, selections].each do |model|
      expect do
        db.transaction(requires_new: true) { model.delete_all }
      end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
    end
    expect do
      db.transaction(requires_new: true) { considered.update_all(accepted: false) }
    end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
    expect(current.effective.claims).to eq([first.claim])
  end

  it "cannot add later assertions or citations to an existing resolution" do
    accepted = accept
    other
    expect do
      db.transaction(requires_new: true) do
        considered.insert_all!([{ resolution_id: accepted.id.value, assertion_id: second.assertion_id.value.to_i,
                                  claim_id: second.claim.id, accepted: false }])
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /sealed/)
    expect do
      db.transaction(requires_new: true) do
        selections.insert_all!([{ resolution_id: accepted.id.value, citation_id: other.id.value }])
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /sealed/)
    expect(current.effective).to eq(accepted)
  end

  it "requires support for each coexisting choice under a multiple-value rule" do
    policy = knowledge.define(vocabulary: CollectionExample::Vocabulary) do
      multiple :stored_at do
        constraint :citation_required, on: :acceptance
      end
    end
    many = library.bind(context, registry: policy)
    both = [first.claim, second.claim]
    expect do
      decide(:accept, claims: both, ids: [support.id], by: many)
    end.to raise_error(knowledge::InvalidDecision, /citation_required/)
    result = decide(:accept, claims: both, ids: [support.id, other.id], by: many)
    expect(result.claims).to match_array(both)
    expect(targets(result.ref, :ACCEPTS)).to match_array(both)
    expect(many.questions.find(id).effective_acceptance).to match_array(both)
  end

  it "loses the standing answer and history when protected graph links disappear" do
    accepted = accept
    reader = library.bind(viewer("reader", 1, false))
    expect(reader.review(id).effective).to eq(accepted)
    edge = context.match.node(:r, ref: accepted.ref).out(:USES_CITATION, :c, edge: :e).return(:e).first.fetch(:e)
    context.update_edge(edge.ref, attrs: { level: 2 })
    expect(reader.review(id).effective).to be_nil
    expect(reader.resolutions_for(id)).to be_empty
    expect(reader.questions.find(id).effective_acceptance).to be_empty
    expect(current.effective).to eq(accepted)
    expect { decide(:dispute, by: reader) }.to raise_error(knowledge::AccessDenied)
  end

  it "keeps the original selection stable when another report agrees" do
    accepted = accept
    key = "agreement"
    source = context.insert_node(:SourceRevision)
    library.sources[key] = CitationExample::Source.new(source, 1)
    session.record(statement: first.statement, source_revision: key, fields: %w[gallery],
                   mapping: "location/v1", activity: "import", extractor: "inventory/v1")
    expect(question).not_to be_pending
    expect(question.counts.reports).to eq(2)
    expect(current.effective.assertion_ids).to eq([first.assertion_id])
    expect(session.resolutions_for(id)).to eq([accepted])
  end

  def race(reviewers, forms)
    ready = Queue.new
    release = Queue.new
    workers = reviewers.zip(forms).map do |reviewer, form|
      Thread.new do
        db.connection_pool.with_connection do |connection|
          ready << connection.object_id
          release.pop(timeout: 8)
          yield reviewer, form
        end
      rescue Pglpg::Knowledge::StaleReview
        :stale
      end
    end
    connections = Array.new(2) { ready.pop(timeout: 5) }
    release.close
    results = workers.map(&:value)
    expect(connections.compact.uniq.size).to eq(2)
    results
  ensure
    release&.close
    workers&.each(&:join)
  end

  it "keeps a batch on one snapshot across concurrent grant loss and rechecks the next call", :concurrent do
    decision = accept
    reader = bind(viewer("batch-reader"))
    args = { subjects: [art], property: :stored_at }
    captured = Queue.new
    release = Queue.new
    allow(library).to receive(:allowed_ids).and_wrap_original do |method, **params|
      ids = method.call(**params)
      next ids unless params[:context].viewer.id == "batch-reader" && params[:kind] == :resolutions

      captured << :selected
      release.pop(timeout: 8)
      events.exists?(action: "withdraw_reader") ? [] : ids
    end
    worker = Thread.new do
      db.connection_pool.with_connection { reader.accepted_facts(**args) }
    end
    expect(captured.pop(timeout: 5)).to eq(:selected)
    events.create!(actor_id: "curator", action: "withdraw_reader", record_id: decision.id.value)
    release.close
    expect(worker.value.facts.map(&:resolution)).to eq([decision])
    expect(reader.accepted_facts(**args).facts).to be_empty
    expect(reader.views(subject: art, property: :stored_at).accepted).to be_empty
  ensure
    release&.close
    worker&.join
  end

  it "requires a stable snapshot when a host supplies an outer transaction", :concurrent do
    db.transaction(isolation: :read_committed) do
      expect { session.accepted_facts(subjects: [art], property: :stored_at) }
        .to raise_error(knowledge::AdapterError, /repeatable read/)
    end
  end

  it "serializes two corrections against the same retired acceptance", :concurrent do
    library.extend(RetirementHost)
    original = accept
    revised = library.register(context, id: "new-book", source: context.insert_node(:Document),
                               kind: :file, blob_id: "new-scan")
    update = report("new", material: revised)
    page = session.locate(material: revised, selector: knowledge::Selector.page(2))
    citation = session.cite(question_id: id, claim: update.claim, reference_id: page.id,
                            supplied_by: update.assertion_id, stance: :supports)
    library.retired << first.source_revision
    session.reproject(first.assertion_id)

    reviewers = [session, bind(viewer("second"))]
    forms = reviewers.map { |reviewer| reviewer.review_after_retirement(id) }
    args = { question_id: id, action: :replace, claims: [update.claim], citation_ids: [citation.id],
             reason: "Verified updated catalogue" }
    results = race(reviewers, forms) do |reviewer, form|
      reviewer.resolve_after_retirement(**args, token: form.token)
    end
    expect(results.count(:stale)).to eq(1)
    winner = results.grep(knowledge::Resolution).fetch(0)
    expect(pointers).to eq([winner.id.value, winner.id.value])
    expect(events.where(action: "retirement").count).to eq(1)
    expect(session.views(question_id: id).history.map(&:decision)).to eq([original, winner])
  end

  it "serializes two reviewers and rejects the stale decision", :concurrent do
    support
    reviewers = [session, bind(viewer("other"))]
    snapshots = reviewers.map { |reviewer| reviewer.review(id) }
    args = { question_id: id, action: :accept, claims: [first.claim], citation_ids: [support.id] }
    results = race(reviewers, snapshots) do |reviewer, snapshot|
      reviewer.resolve(**args, token: snapshot.token)
    end
    expect(results.count(:stale)).to eq(1)
    expect(results.grep(knowledge::Resolution).size).to eq(1)
    expect(totals.first(6)).to eq([1, 1, 1, 1, 1, 1])
  end

  it "rejects an older submission when ingestion acquires the question lock first", :concurrent do
    support
    snapshot = current
    ready = Queue.new
    release = Queue.new
    importer = Thread.new do
      db.connection_pool.with_connection do
        db.transaction do
          report("concurrent")
          ready << :recorded
          release.pop(timeout: 8)
        end
      end
    end
    expect(ready.pop(timeout: 5)).to eq(:recorded)
    expect(current.token).to eq(snapshot.token)
    reviewer = Thread.new do
      db.connection_pool.with_connection do
        ready << :submitting
        decide(:accept, claims: [first.claim], ids: [support.id], token: snapshot.token)
      end
    rescue Pglpg::Knowledge::StaleReview
      :stale
    end
    expect(ready.pop(timeout: 5)).to eq(:submitting)
    release.close
    importer.value
    expect(reviewer.value).to eq(:stale)
    expect(rows.count).to eq(0)
    expect(question).to be_conflicting
  ensure
    release&.close
    importer&.join
    reviewer&.join
  end
end
