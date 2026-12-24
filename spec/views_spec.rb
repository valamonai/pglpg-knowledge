# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../examples/views"

RSpec.describe Pglpg::Knowledge::Views do
  let(:db) { ViewExample::Database }
  let(:knowledge) { Pglpg::Knowledge }
  let(:fixture) { ViewExample::Fixture.new }
  let(:library) { fixture.library }
  let(:context) { fixture.context }
  let(:session) { fixture.session }
  let(:reader) do
    ctx = ViewExample::Graph.for(viewer: ReferenceExample::Viewer.new("viewer", 1, false))
    library.bind(ctx, registry: ViewExample::Review)
  end
  let(:selector) { { subject: fixture.match, property: :played_at } }
  let(:venues) { session.views(**selector) }
  let(:counts) { session.views(subject: fixture.match, property: :injury_count) }
  let(:old) { fixture.report("card-v1", property: :played_at, value: fixture.venue("Cedar Hill")) }
  let(:first_support) { fixture.support(old, "programme-v1", page: 2) }
  let(:id) { first_support.question_id }
  let(:first) { fixture.accept(first_support) }
  let(:updated) { fixture.report("card-v2", property: :played_at, value: fixture.venue("Oak Park")) }
  let(:correction) { fixture.support(updated, "programme-v2", page: 3) }
  let(:replacement) do
    first
    fixture.accept(correction, action: :replace, reason: "Venue correction")
  end

  around do |example|
    url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"]
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" if url.to_s.empty?
    db.establish_connection(url)
    db.transaction do
      DecisionExample.create!(graph: ViewExample::Graph)
      example.run
      raise ActiveRecord::Rollback
    end
  ensure
    db.remove_connection if db.connected?
  end

  def decide(action, **attrs)
    session.resolve(question_id: id, token: session.review(id).token, action:, **attrs)
  end

  def observe(key, value, period: "first half", **attrs)
    fixture.report(key, property: :injury_count, value:, qualifiers: { team: fixture.team, period: }, **attrs)
  end

  def restrict(kind, *hidden)
    allow(library).to receive(:allowed_ids).and_wrap_original do |original, **args|
      grants = original.call(**args)
      args[:kind] == kind ? grants - hidden : grants
    end
  end

  it "gets the same lock suppliers and exact graph paths in a fully visible private graph" do
    replacement
    klass = Class.new(Pglpg::Context) do
      include Pglpg::Knowledge::ScopedReads
      def unfiltered_knowledge_graph? = viewer.writer
    end
    writer = klass.new(ViewExample::Graph, context.viewer)
    expected = session.review_with_history(id)
    writer.with_scoped_reads do
      scoped = library.bind(writer, registry: ViewExample::Review)
      expect(scoped.review_with_history(id)).to eq(expected)
      inputs = scoped.review_lock_inputs(id)
      expect(inputs.current_ids).to match_array(expected.assertions.keys)
      expect(inputs.assertions).to eq(expected.assertions)
      restrict(:citations, correction.id)
      expect(scoped.review(id).latest).to be_nil
    end
  end

  it "looks up private identities and incoming edges only through a trusted context" do
    directory = Pglpg::Knowledge::PostgresGraphDirectory
    expect { directory.new(context) }.to raise_error(knowledge::AccessDenied)
    klass = Class.new(Pglpg::Context) do
      def unfiltered_knowledge_graph? = true
    end
    expect { directory.new(klass.new(ViewExample::Graph, ReferenceExample::Viewer.new("reader", 1, false))) }
      .to raise_error(Pglpg::NotTrusted)
    lookup = directory.new(klass.new(ViewExample::Graph, context.viewer))
    name = "King's Field"
    venue = fixture.venue(name)
    expect(lookup.refs(label: :Venue, property: :name, values: [name, "unknown"])).to eq(name => venue)
    expect(lookup.values(property: :name, refs: [venue])).to eq(venue => name)
    expect { lookup.values(property: :name, refs: [CollectionExample::Artwork]) }.to raise_error(ArgumentError)
    item = fixture.report("directory", property: :played_at, value: venue)
    sql = lookup.incoming_ids_sql(targets: [item.claim], types: [:ASSERTS])
    expect(db.lease_connection.select_values(sql)).to eq([item.source.id])
    fixture.venue(name)
    expect { lookup.refs(label: :Venue, property: :name, values: [name]) }.to raise_error(knowledge::AdapterError)
  end

  it "keeps a single verified scalar witness and discards it on changed scope" do
    klass = Class.new(Pglpg::Context) do
      def unfiltered_knowledge_graph? = true
    end
    adapter = knowledge::PostgresScalarSupport.new(klass.new(ViewExample::Graph, context.viewer),
      questions: CitationExample::Question, memberships: CitationExample::Membership,
      contributions: CitationExample::Contribution, table: :test_witness)
    connection = db.lease_connection
    adapter.install(connection, assertions: CitationExample::Assertion.table_name)
    def library.record_observation?(**) = true

    fixture.report("first", property: :attendance, value: 5, stance: :supports)
    fixture.report("second", property: :attendance, value: 4, stance: :supports)
    fixture.report("other", property: :played_at, value: fixture.venue("Park"), stance: :supports)
    expect(connection.select_value("SELECT COUNT(*) FROM test_witness")).to eq(1)
    CitationExample::Question.where(property_id: "attendance").update_all(scope_version: 2)
    expect(connection.select_value("SELECT COUNT(*) FROM test_witness")).to eq(0)
  end

  def compare_latest
    review = session.review(id)
    current = venues.reviews.fetch(0)
    expect(current.question).to eq(review.question)
    expect(current.latest).to eq(review.latest)
    expect(current.effective).to eq(review.effective)
    expect(current.accepted.map(&:claim)).to eq(review.question.effective_acceptance)
    expect(venues.history.map(&:decision)).to eq(session.resolutions_for(id))
    expect(venues.history.last.accepted).to eq(current.accepted)
    expect(venues.accepted(as_of: current.latest.decided_at)).to eq(current.accepted)
    expect(session.views(question_id: id).accepted).to eq(current.accepted)
  end

  it "requires a scoped lookup, checks the graph and keeps hidden and absent questions indistinguishable" do
    expect { session.views }.to raise_error(ArgumentError)
    expect { session.views(subject: fixture.match) }.to raise_error(ArgumentError)
    expect { session.views(subject: CollectionExample::Artwork, property: :played_at) }.to raise_error(ArgumentError)
    expect { session.views(question_id: "invalid") }.to raise_error(ArgumentError)
    expect { session.views(**selector, question_id: id) }.to raise_error(ArgumentError)
    expect { venues.accepted(as_of: "yesterday") }.to raise_error(ArgumentError)
    expect { venues.history(as_of: Date.today) }.to raise_error(ArgumentError)
    expect(session.views(question_id: knowledge::QuestionId.new("unknown")).reviews).to be_empty
    expect(session.views(question_id: knowledge::QuestionId.new(id.value.upcase)).history).to be_empty
    expect(session.views(subject: context.insert_node(:Match), property: :played_at).candidates).to be_empty
  end

  it "loads the same current review, current observations and ordered history together" do
    replacement
    view = session.views(question_id: id)
    batch = session.review_with_history(id)
    expect(batch.review).to eq(session.review(id))
    expect(session.review_with_history_for(old.statement)).to eq(batch)
    expect(batch.view).to eq(view.reviews.first)
    expect(batch.history).to eq(view.history)
    expect(batch.assertions).to eq(session.assertion_claims([old.assertion_id, updated.assertion_id]))
    expect(session.review_with_history(id, history: false).history).to be_empty

    restrict(:resolutions, replacement.id)
    hidden = session.review_with_history(id)
    expect(hidden.review).to eq(session.review(id))
    expect(hidden.view.accepted).to be_empty
    expect(hidden.history.map(&:decision)).to eq([first])
  end

  it "batches selected current observations and streams visible questions in descending identity order" do
    first
    opening = observe("opening", 5)
    closing = observe("closing", 3, period: "second half")
    limited = observe("limited", 1, period: "extra time", level: 3)
    scope = session.each_review_question.to_a
    ids = scope.map { |item| item.question.id }
    expect(ids.map(&:value)).to eq(ids.map(&:value).sort.reverse)
    expect(scope.flat_map { |item| item.assertions.values.map(&:first) }).to contain_exactly(old, opening, closing, limited)

    visible = reader.review_questions(ids.reverse + [knowledge::QuestionId.new(id.value.upcase)])
    expect(visible.keys).to eq(ids.reverse & reader.each_review_question.map { |item| item.question.id })
    expect(visible.values.flat_map { |item| item.assertions.values.map(&:first) }).to contain_exactly(old, opening, closing)
    expect(visible.fetch(id).question.effective_acceptance).to eq([old.claim])
  end

  it "keeps graph reads bounded when a page contains unrelated scalar claims" do
    25.times do |index|
      observe("scorecard-#{index}", index + 1, period: "period #{index}")
    end
    ids = counts.reviews.map { |item| item.question.id }
    sql_count = lambda do |keys|
      calls = 0
      log = ->(*args) { calls += 1 unless %w[SCHEMA TRANSACTION].include?(args.last[:name]) }
      ActiveSupport::Notifications.subscribed(log, "sql.active_record") do
        expect(session.review_questions(keys).keys).to eq(keys)
      end
      calls
    end

    expect(ids.size).to eq(25)
    expect(sql_count.call(ids)).to be <= sql_count.call(ids.take(3)) + 2
  end

  it "includes pending candidates without evidence and exposes only visible disagreements" do
    old
    expect(venues.candidates.map(&:claim)).to eq([old.claim])
    expect(venues.candidates.first.citations).to be_empty
    expect(venues.accepted).to be_empty
    expect(venues.history).to be_empty
    rival = fixture.report("private", property: :played_at, value: fixture.venue("Hilltop"), level: 3)
    pair = venues.conflicts.fetch(0)
    expect([pair.left.claim, pair.right.claim]).to match_array([old.claim, rival.claim])
    expect(reader.views(**selector).conflicts).to be_empty
    expect(reader.views(**selector).candidates.map(&:claim)).to eq([old.claim])
    expect(venues.accepted).to be_empty
  end

  it "returns the original entity and the selected citation path without writing a shortcut edge" do
    first
    another = fixture.support(old, "another-programme")
    extra = fixture.report("other-card", property: :played_at, value: old.statement.value)
    graph = ViewExample::Graph
    edges = db.lease_connection.select_value("SELECT count(*) FROM #{graph.edges_table}")
    fact = venues.accepted.fetch(0)
    expect(fact).to be_entity
    expect(fact.subject).to eq(fixture.match)
    expect(fact.property).to eq(:played_at)
    expect(context.find(fact.value)[:name]).to eq("Cedar Hill")
    expect(fact.claim).to eq(old.claim)
    expect(fact.resolution).to eq(first)
    expect(fact.assertions).to eq([old])
    expect(fact.citations).to eq([first_support])
    expect(fact.citations.first.source_revision).to eq(old.source_revision)
    expect(fact.citations.first.reference.selector).to eq(knowledge::Selector.page(2))
    expect(venues.candidates.first.citations).to contain_exactly(first_support, another)
    expect(venues.candidates.first.assertions).to contain_exactly(old, extra)
    expect(venues.history.first.candidates.first.assertions).to eq([old])
    expect(db.lease_connection.select_value("SELECT count(*) FROM #{graph.edges_table}")).to eq(edges)
  end

  it "keeps scoped quantities separate, including their typed unit, period and team" do
    opening = observe("opening", 5)
    closing = observe("closing", 3, period: "second half")
    supports = [opening, closing].map { |item| fixture.support(item, item.source_revision) }
    first_count = fixture.accept(supports.first)
    expect(counts.accepted.size).to eq(1)
    fixture.accept(supports.last)
    facts = counts.accepted
    expect(facts.map(&:question_id).uniq.size).to eq(2)
    expect(facts.map { |item| item.value.amount }).to match_array([5, 3])
    expect(facts.map(&:claim)).to match_array([opening.claim, closing.claim])
    expect(counts.conflicts).to be_empty
    facts.each do |fact|
      expect(fact).not_to be_entity
      expect(fact.value.unit).to eq(:player)
      expect(fact.qualifiers).to eq(fact.assertions.first.statement.qualifiers)
      expect(fact.qualifiers.map(&:value)).to include(fixture.team)
      expect(fact.citations.map(&:claim)).to eq([fact.claim])
    end
    expect(counts.accepted(as_of: first_count.decided_at).map(&:claim)).to eq([opening.claim])
    expect(session.views(question_id: supports.first.question_id).accepted.map(&:claim)).to eq([opening.claim])
  end

  it "reads every selected answer across graph pages and rejects extra endpoints" do
    players = 3.times.map do |index|
      fixture.report("card-#{index}", property: :participant, value: context.insert_node(:Player))
    end
    participants = session.views(subject: fixture.match, property: :participant)
    question_id = participants.reviews.first.question.id
    chosen = players.take(2).map(&:claim)
    decision = session.resolve(question_id:, token: session.review(question_id).token, action: :accept, claims: chosen)
    allow(Pglpg.configuration).to receive(:max_rows).and_return(1)
    expect(participants.accepted.map(&:claim)).to match_array(chosen)
    expect(participants.history.first.accepted.map(&:claim)).to match_array(chosen)
    expect(participants.conflicts).to be_empty
    context.insert_edge(:ACCEPTS, from: decision.ref, to: players.last.claim)
    expect(participants.accepted).to be_empty
    expect(participants.history).to be_empty
  end

  it "separates event, observation, recording and decision times and rejects a changed retry" do
    start = Time.new(2025, 8, 3, 14, 0, 0, "+02:00")
    cutoff = start + 2700
    input = { event_at: start, observed_through: cutoff }
    item = observe("timed", 5, **input)
    expect(item.event_at).to eq(start.utc)
    expect(item.observed_through).to eq(cutoff)
    expect(item.recorded_at).to eq(item.created_at)
    expect(observe("timed", 5, **input)).to eq(item)
    expect { observe("timed", 5, **input.merge(observed_through: cutoff + 1)) }.to raise_error(knowledge::AccessDenied)
    expect { observe("invalid", 1, event_at: :unknown) }.to raise_error(ArgumentError)
    decision = fixture.accept(fixture.support(item, "timecard"))
    expect(decision.decided_at).to be >= item.recorded_at
    expect(counts.accepted(as_of: cutoff)).to be_empty
    expect(counts.accepted(as_of: decision.decided_at).first.assertions.first.observed_through).to eq(cutoff)
    expect(old.event_at).to be_nil
    expect(old.observed_through).to be_nil
  end

  it "matches ordered replay through a fresh conflict, request, dispute, replacement and revocation" do
    first
    compare_latest
    correction
    expect(venues.reviews.first.question).to be_pending
    expect(venues.conflicts.size).to eq(1)
    expect(venues.accepted.first.claim).to eq(old.claim)
    request = decide(:request_evidence, reason: "Find the original programme")
    compare_latest
    dispute = decide(:dispute)
    compare_latest
    replacement
    compare_latest
    revoke = decide(:revoke)
    compare_latest
    expect(venues.accepted).to be_empty
    expect(venues.history.map(&:effective)).to eq([first, first, first, replacement, nil])
    expect(venues.history(as_of: dispute.decided_at).map(&:decision)).to eq([first, request, dispute])
    expect(venues.accepted(as_of: first.decided_at - Rational(1, 1_000_000))).to be_empty
    expect(venues.accepted(as_of: request.decided_at).first.resolution).to eq(first)
    expect(venues.accepted(as_of: replacement.decided_at).first.resolution).to eq(replacement)
    expect(venues.accepted(as_of: revoke.decided_at)).to be_empty
  end

  it "reconstructs retired assertions and selected material versions without current membership" do
    replacement
    [old, updated].each do |item|
      library.retired << item.source_revision
      session.reproject(item.assertion_id)
    end
    expect(session.questions.find(id)).to be_nil
    expect(venues.reviews).to be_empty
    historical = session.views(question_id: id)
    expect(historical.history.map(&:decision)).to eq([first, replacement])
    previous = historical.accepted(as_of: first.decided_at).first
    expect(previous.claim).to eq(old.claim)
    expect(previous.assertions).to eq([old])
    expect(previous.citations.first.reference.material.id).to eq("programme-v1")
    expect(venues.accepted(as_of: replacement.decided_at).first.citations.first.reference.material.id).to eq("programme-v2")
    library.levels["programme-v1"] = 4
    expect(historical.accepted(as_of: first.decided_at)).to be_empty
    expect(historical.history.map(&:decision)).to eq([replacement])
  end

  it "selects the real replacement before applying grants and never falls back to an older answer" do
    replacement
    request = decide(:request_evidence, reason: "Verify the programme date")
    saved = reader.views(**selector)
    expect(saved.accepted.first.claim).to eq(updated.claim)
    restrict(:resolutions, replacement.id)
    expect(saved.accepted).to be_empty
    expect(saved.accepted(as_of: replacement.decided_at)).to be_empty
    expect(saved.accepted(as_of: request.decided_at)).to be_empty
    expect(saved.history.map(&:decision)).to eq([first])
    expect(saved.accepted(as_of: first.decided_at).first.claim).to eq(old.claim)
    expect(saved.candidates.size).to eq(2)
  end

  it "rechecks the original supplying assertion, including when it proposed another value" do
    old
    rival = updated
    support = fixture.support(rival, "same-venue", claim: old.claim)
    choice = fixture.accept(support)
    expect(venues.accepted.first.citations.first.supplied_by).to eq(rival.assertion_id)
    library.sources.delete(rival.source_revision)
    expect(venues.accepted(as_of: choice.decided_at)).to be_empty
    expect(venues.history).to be_empty
  end

  it "does not reconstruct an event when the host withholds its original provenance" do
    first
    expect(venues.history.map(&:decision)).to eq([first])
    allow(library).to receive(:report_provenance).and_return({})
    saved = library.bind(context, registry: ViewExample::Review).views(**selector)
    expect(saved.accepted(as_of: first.decided_at)).to be_empty
    expect(saved.history).to be_empty
  end

  it "checks citation, graph, actor, project and material access on retained queries" do
    first
    saved = reader.views(**selector)
    expect(saved.history.size).to eq(1)
    restrict(:citations, first_support.id)
    expect(saved.accepted(as_of: first.decided_at)).to be_empty
    expect(saved.history).to be_empty
    allow(library).to receive(:allowed_ids).and_call_original
    restrict(:actors, "curator")
    expect(saved.history).to be_empty
    allow(library).to receive(:allowed_ids).and_call_original
    version = library.versions.fetch("programme-v1")
    library.versions[version.id] = version.with(blob_id: "changed")
    expect(saved.history).to be_empty
    library.versions[version.id] = version
    expect(saved.history.size).to eq(1)
    edge = context.match.node(:decision, ref: first.ref).out(:ACCEPTS, :claim, edge: :link).return(:link).first.fetch(:link)
    context.delete_edge(edge.ref)
    expect(saved.history).to be_empty
    expect(saved.accepted).to be_empty
    allow(library).to receive(:project?).and_return(false)
    expect { saved.history }.to raise_error(knowledge::AccessDenied)
    expect { saved.candidates }.to raise_error(knowledge::AccessDenied)
  end
end
