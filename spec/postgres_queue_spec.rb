# frozen_string_literal: true

require_relative "spec_helper"
require_relative "support/scorecards"
require_relative "../examples/queue"
require_relative "../examples/decisions"

RSpec.describe Pglpg::Knowledge::PostgresQueue do
  include_context "scorecards"

  def create_fixtures = QueueExample.create!

  let(:knowledge) { Pglpg::Knowledge }
  let(:host) { QueueExample::Host.new(facets:) }
  let(:restricted) { host.bind(graph.for(viewer: RecordingExample::Viewer.new("indexer", 1, true))) }
  let(:facets) do
    lambda do |question:, **|
      values = question.candidates.map { |candidate| candidate.statement.value.amount.to_i }
      { text: values.map { |n| "count_#{n}%" }.join(" "), projects: values.map { |n| "project-#{n}" } }
    end
  end

  def add(key, value, subject: match_ref, level: 1, period: "first half")
    record(statement: count(value, subject:, period:), source_revision: add_card(key, level:))
  end

  def compare(by = session, level: 3)
    other = QueueExample::Host.new(indexed: false, facets:)
    other.sources.merge!(host.sources)
    other.retired.merge(host.retired)
    other.redirects.merge!(host.redirects)
    expected = other.bind(graph.for(viewer: RecordingExample::Viewer.new("check", level, false))).questions
    actual = by.questions
    expect(actual.count).to eq(expected.count)
    expect(actual.summary).to eq(expected.summary)
    expect(actual.to_a).to eq(expected.to_a)
    expect(actual.conflicting.count).to eq(expected.conflicting.count)
    expect(actual.pending.count).to eq(expected.pending.count)
  end

  it "rejects invalid filters, unconfigured refreshes and invalid adapter summaries" do
    q = session.questions
    expect { q.order(:random) }.to raise_error(ArgumentError)
    expect { q.search(" ") }.to raise_error(ArgumentError)
    expect { q.for_property("injury_count") }.to raise_error(ArgumentError)
    expect { q.for_project("") }.to raise_error(ArgumentError)
    expect { reader.refresh_queue! }.to raise_error(knowledge::AccessDenied)
    expect { QueueExample::Host.new(indexed: false).bind(context).refresh_queue! }.to raise_error(knowledge::ConfigurationError)
    fake = knowledge::Questions.new(:score) { knowledge::QueueSummary.new(1, 2, 0) }
    expect { fake.summary }.to raise_error(knowledge::AdapterError)
    expect { fake.ids }.to raise_error(knowledge::AdapterError)
    expect { described_class.new(entries: QueueExample::Entry, audience: nil) }.to raise_error(knowledge::ConfigurationError)
  end

  it "selects whole questions by a visible match, without reducing the evidence or accepting SQL wildcards" do
    add("a", 5)
    add("b", 3, level: 3)
    add("c", 7, period: "later")
    query = session.questions.pending.for_subject(match_ref).for_property(:injury_count)
    [false, true].each do |indexed|
      if indexed
        session.refresh_queue!
        restricted.refresh_queue!
      end
      expect(query.count).to eq(2)
      expect(query.for_property(:played_at).count).to be_zero
      matched = query.search("COUNT_3%").for_project("project-3").conflicting
      expect(matched.count).to eq(1)
      expect(matched.summary).to eq(knowledge::QueueSummary.new(1, 1, 1))
      item = matched.to_a.fetch(0)
      expect(item.candidates.size).to eq(2)
      expect(item.counts.reports).to eq(2)
      expect(matched.page(3).per(2).find(item.id)).to eq(item)
      expect(query.search("count_%").count).to eq(0)
      expect(query.search("count_3%").reviewed.find(item.id)).to be_nil
      expect(reader.questions.for_project("project-3").count).to be_zero
      expect(reader.questions.search("count_3%").count).to be_zero
      expect(reader.questions.conflicting.summary.total).to be_zero
    end
  end

  it "matches a full recomputation for new, retired and redirected claims on both ends of a merge" do
    original = add("a", 5)
    other = context.insert_node(:Match)
    target = add("b", 5, subject: other)
    session.refresh_queue!
    source_id = session.questions.for_subject(match_ref).to_a.first.id
    add("c", 2, subject: other, level: 3)
    compare
    host.redirects[original.claim] = target.claim
    session.reproject(original.assertion_id)
    expect(session.questions.find(source_id)).to be_nil
    expect(session.questions.count).to eq(1)
    compare
    session.refresh_queue!
    host.retired << target.source_revision
    session.reproject(target.assertion_id)
    add("replacement", 8, subject: other)
    compare
    session.refresh_queue!
    compare
  end

  it "preserves ascending and descending page boundaries through visible and hidden changes" do
    cards = 9.times.map { |i| add("card-#{i}", 1, period: "slot-#{i}") }
    restricted.refresh_queue!
    before = reader.questions.to_a
    add("private", 9, level: 3, period: "private")
    add("private-rival", 7, level: 3, period: "slot-1")
    expect(reader.questions.to_a).to eq(before)
    expect(reader.questions.summary).to eq(knowledge::QueueSummary.new(9, 9, 0))
    cards.values_at(1, 3, 8).each do |item|
      host.retired << item.source_revision
      session.reproject(item.assertion_id)
    end
    4.times { |i| add("new-#{i}", 3, period: "new-#{i}") }
    expected = reader.questions.to_a.map(&:id).sort_by(&:value)
    expect(expected.size).to eq(10)
    %i[asc desc].each do |direction|
      q = reader.questions.order(direction).per(3)
      expect((1..5).flat_map { |page| q.page(page).to_a.map(&:id) }).to eq(direction == :asc ? expected : expected.reverse)
      expect((1..5).flat_map { |page| q.page(page).ids }).to eq(direction == :asc ? expected : expected.reverse)
      expect(q.page(5).summary.total).to eq(10)
      expect(q.page(3).count).to eq(10)
    end
    compare(reader, level: 1)
    restricted.refresh_queue!
    compare(reader, level: 1)
  end

  it "isolates audience revisions and rechecks membership on a retained query" do
    add("a", 1)
    add("b", 3, level: 3)
    add("private", 5, level: 3, period: "other")
    session.refresh_queue!
    restricted.refresh_queue!
    saved = session.questions
    expect(saved.summary).to eq(knowledge::QueueSummary.new(2, 2, 1))
    expect(reader.questions.summary).to eq(knowledge::QueueSummary.new(1, 1, 0))
    host.sources.delete("private")
    host.sources.delete("b")
    host.access_revision += 1
    expect(saved.summary).to eq(knowledge::QueueSummary.new(1, 1, 0))
    session.refresh_queue!
    expect(saved.count).to eq(1)
    allow(host).to receive(:project?).and_return(false)
    expect { saved.count }.to raise_error(knowledge::AccessDenied)
    expect { saved.summary }.to raise_error(knowledge::AccessDenied)
  end

  it "updates only changed projections and rolls refreshes back with the underlying transaction" do
    3.times { |i| add("card-#{i}", 1, period: i.to_s) }
    session.refresh_queue!
    batches = []
    allow(host).to receive(:provenance).and_wrap_original do |original, **args|
      batches << args.fetch(:assertions).size
      original.call(**args)
    end
    session.refresh_queue!
    expect(session.questions.count).to eq(3)
    expect(session.questions.summary.total).to eq(3)
    expect(batches).to be_empty
    db.transaction(requires_new: true) do
      add("new", 4, period: "1")
      session.refresh_queue!
      expect(batches).to eq([2])
      expect(session.questions.conflicting.count).to eq(1)
      raise ActiveRecord::Rollback
    end
    expect(session.questions.conflicting.count).to eq(0)
    expect(QueueExample::Entry.count).to eq(3)
  end

  it "rejects an invalid access key and refuses to write from a different database" do
    broken = described_class.new(entries: QueueExample::Entry, audience: ->(**) { " " })
    allow(QueueExample::Entry).to receive(:lease_connection).and_return(Object.new)
    expect { session.refresh_queue! }.to raise_error(knowledge::AdapterError)
    allow(QueueExample::Entry).to receive(:lease_connection).and_call_original
    bad = QuestionExample::Host.new(queue: broken).bind(context)
    expect { bad.questions.count }.to raise_error(knowledge::AccessDenied)
  end

  it "counts without graph reconstruction and hydrates only the selected page" do
    6.times { |i| add("q-#{i}", 1, period: i.to_s) }
    session.refresh_queue!
    sql = []
    counter = ->(*args) { sql << args.last[:sql] if args.last[:sql].start_with?("SELECT") }
    db.uncached do
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        expect(session.questions.pending.count).to eq(6)
      end
    end
    expect(sql.size).to be <= 3
    sql.clear
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      expect(session.questions.pending.per(2).ids.size).to eq(2)
    end
    expect(sql.size).to be <= 3
    expect(sql.join).not_to match(/score_(nodes|edges|assertions|memberships|contributions)/)
    expect(host).to receive(:provenance).with(hash_including(assertions: have_attributes(size: 2))).once.and_call_original
    expect(session.questions.page(2).per(2).to_a.size).to eq(2)
  end
end

RSpec.describe "indexed review decisions" do
  let(:db) { DecisionExample::Database }
  let(:graph) { DecisionExample::Graph }

  around do |example|
    url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"]
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" if url.to_s.empty?
    db.establish_connection(url)
    db.transaction do
      DecisionExample.create!
      Pglpg::Knowledge::PostgresQueue.create_table!(db.lease_connection, table: :review_queue, questions: :library_questions)
      example.run
      raise ActiveRecord::Rollback
    end
  ensure
    db.remove_connection if db.connected?
  end

  it "matches live decision history through conflict, replacement, restricted access and revocation" do
    entry = Class.new(db) { self.table_name = "review_queue" }
    revision = 1
    queue = Pglpg::Knowledge::PostgresQueue.new(entries: entry, audience: ->(**) { "staff-#{revision}" })
    library = DecisionExample::Library.new
    allow(library).to receive(:refresh_queue?).and_return(true)
    context = graph.for(viewer: ReferenceExample::Viewer.new("curator", 2, true))
    library.actors.register(context)
    indexed = library.bind(context, queue:)
    live = library.bind(context)
    art = context.insert_node(:Artwork)
    report = lambda do |name|
      book = library.register(context, id: name, source: context.insert_node(:Document), kind: :file, blob_id: name)
      item = CitationExample.report(context, library, indexed, art, name, material: book)
      id = live.questions.to_a.first.id
      passage = live.locate(material: book, selector: Pglpg::Knowledge::Selector.page(1))
      citation = live.cite(question_id: id, claim: item.claim, supplied_by: item.assertion_id,
                           reference_id: passage.id, stance: :supports)
      [id, item.claim, citation.id]
    end
    id, first, support = report.call("first")
    compare = lambda do
      expect(indexed.questions.summary).to eq(live.questions.summary)
      expect(indexed.questions.pending.count).to eq(live.questions.pending.count)
      expect(indexed.questions.to_a).to eq(live.questions.to_a)
      expect(indexed.questions.find(id)).to eq(live.questions.find(id))
      indexed.refresh_queue!
      expect(indexed.questions.reviewed.count).to eq(live.questions.reviewed.count)
    end
    compare.call
    indexed.resolve(question_id: id, token: indexed.review(id).token, action: :accept,
                    claims: [first], citation_ids: [support])
    compare.call
    _, second, other = report.call("second")
    compare.call
    expect(indexed.questions.pending.count).to eq(1)
    replacement = indexed.resolve(question_id: id, token: indexed.review(id).token, action: :replace,
                                  claims: [second], citation_ids: [other], reason: "Revised inventory")
    compare.call
    allow(library).to receive(:allowed_ids).and_wrap_original do |original, **args|
      grants = original.call(**args)
      args[:kind] == :resolutions ? grants - [replacement.id] : grants
    end
    revision += 1
    compare.call
    expect(indexed.questions.pending.to_a.first.effective_acceptance).to be_empty
    allow(library).to receive(:allowed_ids).and_call_original
    revision += 1
    indexed.resolve(question_id: id, token: indexed.review(id).token, action: :revoke)
    compare.call
    expect(indexed.questions.pending.count).to eq(1)
  end
end
