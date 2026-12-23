# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../examples/views"

RSpec.describe "Batched accepted facts" do
  let(:db) { ViewExample::Database }
  let(:knowledge) { Pglpg::Knowledge }
  let(:fixture) { ViewExample::Fixture.new }
  let(:library) { fixture.library }
  let(:context) { fixture.context }
  let(:session) { fixture.session }
  let(:venue) { fixture.venue("North Hall") }

  around do |example|
    url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"]
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" if url.to_s.empty?
    db.establish_connection(url)
    db.transaction(isolation: :repeatable_read) do
      DecisionExample.create!(graph: ViewExample::Graph)
      example.run
      raise ActiveRecord::Rollback
    end
  ensure
    db.remove_connection if db.connected?
  end

  def match(key, level: 1, approve: true)
    subject = context.insert_node(:Match)
    allow(fixture).to receive(:match).and_return(subject)
    item = fixture.report(key, property: :played_at, value: venue, level:)
    fixture.accept(fixture.support(item, "book-#{key}")) if approve
    subject
  end

  def replay(by, subjects, property = :played_at)
    subjects.uniq.flat_map { |subject| by.views(subject:, property:).accepted }
  end

  def read(subjects, by: session, **options)
    by.accepted_facts(subjects:, property: :played_at, **options)
  end

  it "preserves input order, skips pending and hidden facts, and probes only authorized overflow" do
    one = match("first")
    hidden = match("private", level: 3)
    pending = match("pending", approve: false)
    two = match("second")
    visitor = ViewExample::Graph.for(viewer: ReferenceExample::Viewer.new("guest", 1, false))
    subjects = [two, pending, two, hidden, one]
    by = library.bind(visitor, registry: ViewExample::Review)
    expected = replay(by, subjects)
    expect(expected.map(&:subject)).to eq([two, one])
    expect(read(subjects, by:, limit: 1).overflow?).to be(true)
    full = read(subjects, by:, limit: 2)
    expect(full.overflow?).to be(false)
    expect(full.facts).to eq(expected)
    expect(full.facts).to be_frozen
    tail = read(subjects, by:, limit: 1, offset: 1)
    expect(tail.facts).to eq([expected.last])
    expect(tail.overflow?).to be(false)
    expect(read(subjects, limit: 2).overflow?).to be(true)
    expect(read([], by:).facts).to be_empty
    expect(by.accepted_facts(question_ids: []).overflow?).to be(false)
  end

  it "chooses a global replacement before applying object, permission or material filters" do
    other = match("other")
    changed = match("old")
    correction = fixture.report("new", property: :played_at, value: fixture.venue("New Hall"))
    replacement = fixture.accept(fixture.support(correction, "register"), action: :replace, reason: "Corrected")
    refs = [changed, other]
    expect(read(refs).facts).to eq(replay(session, refs))
    expect(read(refs, object: venue, limit: 1).facts.map(&:subject)).to eq([other])
    expect(read(refs, object: venue, limit: 1).overflow?).to be(false)
    library.versions["register"] = library.versions.fetch("register").with(blob_id: "replaced")
    expect(read(refs).facts.map(&:subject)).to eq([other])
    expect(read(refs).facts).to eq(replay(session, refs))
    expect(replacement.claims).to eq([correction.claim])
  end

  def hide(kind, value)
    allow(library).to receive(:allowed_ids).and_wrap_original do |method, **args|
      ids = method.call(**args)
      args[:kind] == kind ? ids - [value] : ids
    end
  end

  it "rejects mixed, ill-typed and oversized selectors before reading data" do
    ref = fixture.match
    key = knowledge::QuestionId.new("not-a-uuid")
    expect(session.accepted_facts(question_ids: [key]).facts).to be_empty
    [{}, { subjects: [ref] }, { subjects: [ref], property: :played_at, question_ids: [] },
     { question_ids: [ref] }, { question_ids: ["id"] }, { question_ids: [key], property: :played_at },
     { subjects: [TournamentExample::Graph.ref(:node, 1)], property: :played_at },
     { subjects: [], property: :played_at, object: 1 }, { subjects: [ref] * 501, property: :played_at },
     { question_ids: [], limit: 0 }, { question_ids: [], limit: 501 }, { question_ids: [], offset: -1 }].each do |input|
      expect { session.accepted_facts(**input) }.to raise_error(ArgumentError)
    end
    allow(library).to receive(:project?).and_return(false)
    expect { read([]) }.to raise_error(knowledge::AccessDenied)
  end

  it "preserves every scope and the order of question IDs and selected citations" do
    [5, 3].each_with_index do |value, i|
      source = fixture.report("period-#{i}", property: :injury_count, value:,
                              qualifiers: { team: fixture.team, period: "half-#{i}" })
      links = 3.times.map { |j| fixture.support(source, "book-#{i}-#{j}", page: j + 1) }
      key = links.first.question_id
      session.resolve(question_id: key, token: session.review(key).token, action: :accept,
                      claims: [source.claim], citation_ids: links.reverse.map(&:id))
    end
    original = replay(session, [fixture.match], :injury_count)
    expect(original.size).to eq(2)
    page = session.accepted_facts(subjects: [fixture.match], property: :injury_count)
    expect(page.facts).to eq(original)
    keys = original.map(&:question_id).reverse
    expect(session.accepted_facts(question_ids: keys * 2).facts).to eq(original.reverse)
    expect(session.accepted_facts(question_ids: keys, limit: 1).overflow?).to be(true)
  end

  it "counts values rather than questions and detects an extra graph endpoint" do
    items = 3.times.map do |index|
      fixture.report("team-#{index}", property: :participant, value: context.insert_node(:Player))
    end
    key = session.views(subject: fixture.match, property: :participant).reviews.first.question.id
    winner = session.resolve(question_id: key, token: session.review(key).token, action: :accept,
                             claims: items.take(2).map(&:claim))
    allow(Pglpg.configuration).to receive(:max_rows).and_return(1)
    all = session.accepted_facts(question_ids: [key])
    expect(all.facts.size).to eq(2)
    expect(all.facts).to eq(session.views(question_id: key).accepted)
    expect(session.accepted_facts(question_ids: [key], limit: 1).overflow?).to be(true)
    context.insert_edge(:ACCEPTS, from: winner.ref, to: items.last.claim)
    expect(session.accepted_facts(question_ids: [key]).facts).to be_empty
  end

  it "requires the exact latest and standing decisions even when they differ" do
    refs = [match("normal"), match("contested")]
    key = replay(session, refs).last.question_id
    dispute = session.resolve(question_id: key, token: session.review(key).token, action: :dispute)
    expect(read(refs).facts).to eq(replay(session, refs))
    expect(read(refs).facts.length).to eq(2)
    hide(:resolutions, dispute.id)
    expect(read(refs).facts).to eq(replay(session, refs))
    expect(read(refs, limit: 1).overflow?).to be(false)
  end

  it "never accepts another question's in-batch decision from a stale pointer" do
    refs = [match("first"), match("second")]
    first, second = replay(session, refs)
    wrong = second.resolution.id.value
    CitationExample::Question.where(id: first.question_id.value).update_all(
      latest_resolution_id: wrong, effective_acceptance_id: wrong
    )
    expect(read(refs).facts).to eq([second])
  end

  %i[assertions citations resolutions references].each do |kind|
    it "does not restore an old answer or count hidden #{kind} toward overflow" do
      refs = [match("one"), match("changed")]
      amendment = fixture.report("correction", property: :played_at, value: fixture.venue("Revised"))
      item = fixture.support(amendment, "correction-book")
      decision = fixture.accept(item, action: :replace, reason: "Amendment")
      expect(read(refs, limit: 1).overflow?).to be(true)
      hidden = { assertions: amendment.assertion_id, citations: item.id, resolutions: decision.id,
                 references: item.reference.id }.fetch(kind)
      hide(kind, hidden)
      page = read(refs, limit: 1)
      expect(page.overflow?).to be(false)
      expect(page.facts).to eq(replay(session, refs))
      expect(page.facts.map(&:subject)).to eq([refs.first])
    end
  end

  it "checks retired inputs under current provenance grants" do
    a = fixture.report("old", property: :played_at, value: venue)
    fixture.accept(fixture.support(a, "book-old"))
    b = fixture.report("new", property: :played_at, value: fixture.venue("South"))
    fixture.accept(fixture.support(b, "book-new"), action: :replace, reason: "Verified")
    library.retired << a.source_revision
    session.reproject(a.assertion_id)
    expect(read([fixture.match]).facts.map(&:claim)).to eq([b.claim])
    allow(library).to receive(:report_provenance).and_wrap_original do |method, **args|
      method.call(**args).except(a.assertion_id)
    end
    limited = library.bind(context, registry: ViewExample::Review)
    expect(read([fixture.match], by: limited).facts).to be_empty
  end

  it "does not use a partial statement after a shared object's graph path is altered" do
    refs = [match("one"), match("two"), match("three")]
    claim = replay(session, refs).last.claim
    context.insert_edge(:OBJECT_Venue, from: claim, to: fixture.venue("Extra"))
    expect(read(refs).facts).to eq(replay(session, refs))
    expect(read(refs).facts.map(&:subject)).to eq(refs.take(2))
  end

  it "continues past a full chunk of unanswered questions to probe overflow" do
    first = match("first")
    rest = 50.times.map { |i| match("waiting-#{i}", approve: false) }
    last = match("last")
    refs = [first, *rest, last]
    page = read(refs, limit: 1)
    expect(page.facts.map(&:subject)).to eq([first])
    expect(page.overflow?).to be(true)
    expect(read(refs, limit: 2).facts).to eq(replay(session, refs))
  end

  it "uses the verified scalar path with a projection that only exposes single endpoints" do
    refs = [match("one"), match("two")]
    original = replay(session, refs)
    projection = Class.new(knowledge::KeyedEdges) { undef_method :endpoints_many }.new
    allow(knowledge::PostgresAssertions).to receive(:new).and_wrap_original do |method, **args, &block|
      method.call(**args, projection:, &block)
    end
    by = library.bind(context, registry: ViewExample::Review)
    expect(read(refs, by:).facts).to eq(original)
    hide(:actors, "curator")
    expect(read(refs, by:).facts).to be_empty
  end

  it "limits round trips by batch and handles a smaller graph page without losing facts" do
    refs = 12.times.map { |i| match("test-#{i}") }
    calls = lambda do |input|
      count = 0
      log = ->(*args) { count += 1 unless %w[SCHEMA TRANSACTION].include?(args.last[:name]) }
      ActiveSupport::Notifications.subscribed(log, "sql.active_record") do
        expect(read(input).facts.size).to eq(input.length)
      end
      count
    end
    expect(calls.call(refs)).to be <= calls.call(refs.take(3)) + 2
    allow(Pglpg.configuration).to receive(:max_rows).and_return(3)
    expect(read(refs).facts).to eq(replay(session, refs))
  end
end
