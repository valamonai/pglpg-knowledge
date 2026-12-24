# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../examples/citations"

RSpec.describe Pglpg::Knowledge::PostgresCitations do
  before(:context) do
    url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"]
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" if url.to_s.empty?
    CitationExample::Database.establish_connection(url)
  end

  after(:context) do
    CitationExample::Database.remove_connection if CitationExample::Database.connected?
  end

  around do |example|
    if example.metadata[:concurrent]
      db.transaction { CitationExample.create! }
      begin
        example.run
      ensure
        db.transaction do
          [rows, events, CitationExample::Contribution, CitationExample::Membership, questions,
           CitationExample::Assertion, ReferenceExample::Event, ReferenceExample::Passage, ReferenceExample::Pin].each do |model|
            db.lease_connection.drop_table(model.table_name)
          end
          %w[library_attributions library_assertions library_passages library_pins].each do |name|
            db.lease_connection.execute("DROP FUNCTION #{name}_immutable()")
          end
          graph.storage.drop!
        end
      end
    else
      db.transaction do
        CitationExample.create!
        example.run
        raise ActiveRecord::Rollback
      end
    end
  end

  let(:graph) { CitationExample::Graph }
  let(:db) { CitationExample::Database }
  let(:rows) { CitationExample::Attribution }
  let(:questions) { CitationExample::Question }
  let(:events) { CitationExample::Event }
  let(:library) { CitationExample::Library.new }
  let(:context) { viewer("curator") }
  let(:session) { library.bind(context) }
  let(:reader) { library.bind(viewer("reader", 1, false)) }
  let(:processor) { library.bind(viewer("processor"), suggestions: true) }
  let(:reviewer) { library.bind(context, suggestions: true) }
  let(:knowledge) { Pglpg::Knowledge }
  let(:art) { context.insert_node(:Artwork) }
  let(:book) { file("catalogue") }
  let(:first) { report("a", material: book) }
  let(:second) { report("b") }
  let(:passage) { locate(book, 17) }
  let(:question_id) do
    first
    session.questions.for_subject(art).to_a.fetch(0).id
  end

  def viewer(name, level = 3, writer = true) = graph.for(viewer: ReferenceExample::Viewer.new(name, level, writer))

  def file(key, level: 1)
    library.register(context, id: key, source: context.insert_node(:Document), kind: :file, blob_id: "blob-#{key}", level:)
  end

  def report(key, artwork: art, **options)
    CitationExample.report(context, library, session, artwork, key, **options)
  end

  def locate(material, page) = session.locate(material:, selector: Pglpg::Knowledge::Selector.page(page))

  def input
    { question_id:, claim: first.claim, supplied_by: first.assertion_id, reference_id: passage.id, stance: :supports }
  end

  def cite(**options) = session.cite(**input.merge(options))
  def question = session.questions.find(question_id)
  def version = questions.find(question_id.value).lock_version

  def accepted?(ids, item: first, by: session)
    by.validate(item.statement, stage: :acceptance, citation_ids: ids).valid?
  end

  def graph_totals
    [rows.count, context.match.node(:n, :Citation).count, events.where(action: "citation_created").count, version]
  end

  def link(node, type) = context.match.node(:n, ref: node).out(type, :to, edge: :e).return(:e).first.fetch(:e)

  it "requires an explicit supporting citation to the exact candidate" do
    expect(accepted?([first.assertion_id, passage.id])).to be(false)
    expect(question.counts.evidence).to eq(0)
    support = cite
    opposite = cite(claim: second.claim, stance: :contradicts)
    expect(support.id).to be_a(knowledge::CitationId)
    expect(support.reference).to eq(opposite.reference)
    expect(support.claim).not_to eq(opposite.claim)
    expect(opposite.source_revision).to eq(first.source_revision)
    expect(support.actor_id).to eq("curator")
    expect(support.created_at).to be_frozen
    expect(reader.citation(support.id)).to eq(support)
    expect(accepted?([support.id], by: reader)).to be(true)
    expect(accepted?([support.id, opposite.id], item: second)).to be(false)
    expect(accepted?([opposite.id])).to be(false)
    expect(session.validate(first.statement, stage: :publishing, citation_ids: [support.id])).to be_valid
    expect(session.validate(second.statement, stage: :publishing, citation_ids: [opposite.id])).not_to be_valid
    expect(question.candidates.map { |candidate| candidate.counts.evidence }).to eq([1, 1])
    expect(question.counts.evidence).to eq(1)
    expect(question.counts.reports).to eq(2)
    expect(link(support.ref, :USES).target).to eq(passage.ref)
    expect(link(support.ref, :SUPPORTS).target).to eq(first.claim)
    expect(link(opposite.ref, :CONTRADICTS).target).to eq(second.claim)
    expect(context.find(support.ref).properties).to eq(citation_id: support.id.to_s)
  end

  it "keeps several passages from a file, deduplicates retries and counts a passage once across reviewers" do
    before = version
    one = cite
    expect(cite).to eq(one)
    expect(version).to eq(before + 1)
    two = cite(reference_id: locate(book, 21).id)
    another = library.bind(viewer("registrar")).cite(**input)
    expect(another.actor_id).to eq("registrar")
    expect(session.citations_for(question_id:, claim: first.claim)).to match_array([one, two, another])
    expect(question.counts.evidence).to eq(2)
    expect(graph_totals).to eq([3, 3, 3, before + 3])
    expect { cite(stance: :contradicts) }.to raise_error(knowledge::AccessDenied)
    expect(session.citation(one.id)).to eq(one)
  end

  it "checks supply paths only for assertions referenced by citation rows" do
    checked_sources = []
    tracking_store = Class.new(described_class) do
      define_method(:supplies) do |context, materials, sources:|
        checked_sources << sources
        super(context, materials, sources:)
      end
    end
    build_tracker = tracking_store.method(:new)
    allow(described_class).to receive(:new, &build_tracker)

    second
    citation = cite(claim: second.claim)
    expect(reader.citation(citation.id)).to eq(citation)
    expect(checked_sources.uniq).to eq([[first.source]])

    context.delete_edge(link(first.source, :PROVIDES).ref)
    expect(reader.citation(citation.id)).to be_nil
  end

  it "rejects unrelated reports, other questions, forged references and noncanonical targets" do
    unrelated = report("other", artwork: context.insert_node(:Artwork), material: book)
    foreign = locate(file("unrelated"), 1)
    before = graph_totals
    [{ claim: unrelated.claim }, { supplied_by: unrelated.assertion_id }, { supplied_by: second.assertion_id },
     { reference_id: foreign.id }, { claim: art }, { question_id: knowledge::QuestionId.new(SecureRandom.uuid) },
     { reference_id: knowledge::ReferenceId.new(SecureRandom.uuid) }].each do |change|
      expect { cite(**change) }.to raise_error(knowledge::AccessDenied, "citation unavailable")
    end
    expect { cite(claim: CollectionExample::Artwork) }.to raise_error(ArgumentError)
    expect { cite(supplied_by: passage.id) }.to raise_error(ArgumentError)
    expect { cite(stance: :neutral) }.to raise_error(ArgumentError)
    expect { cite(actor_id: "another") }.to raise_error(ArgumentError)
    expect(graph_totals.first(3)).to eq(before.first(3))
  end

  it "refuses a live URL even when the supplying report provides it" do
    live = library.register(context, id: "web", source: context.insert_node(:Document),
                            kind: :live_url, url: "https://catalogue.example/")
    context.insert_edge(:PROVIDES, from: first.source, to: live.ref)
    whole = session.locate(material: live, selector: knowledge::Selector.whole)
    expect { cite(reference_id: whole.id) }.to raise_error(knowledge::AccessDenied)
    expect(rows.count).to eq(0)
  end

  it "invalidates stale versions, retired supplying reports and withdrawn candidates on every read" do
    item = cite(claim: second.claim)
    expect(accepted?([item.id], item: second)).to be(true)
    library.versions[book.id] = book.with(blob_id: "changed")
    expect(session.citation(item.id)).to be_nil
    expect(accepted?([item.id], item: second)).to be(false)
    expect { cite }.to raise_error(knowledge::AccessDenied)
    library.versions[book.id] = book
    [first, second].each do |assertion|
      library.retired << assertion.source_revision
      expect(session.citation(item.id)).to be_nil
      expect(accepted?([item.id], item: second)).to be(false)
      expect(question.counts.evidence).to eq(0)
      library.retired.clear
    end
    expect(session.citation(item.id)).to eq(item)
  end

  it "hides the full attribution when any graph link or its source is restricted" do
    item = cite
    [link(item.ref, :USES), link(item.ref, :SUPPORTS), link(first.source, :PROVIDES),
     link(first.source, :ASSERTS), link(passage.ref, :LOCATES), link(book.ref, :VERSION_OF)].each do |edge|
      context.update_edge(edge.ref, attrs: { level: 3 })
      expect(reader.citation(item.id)).to be_nil
      expect(reader.citations_for(question_id:, claim: first.claim)).to be_empty
      expect(accepted?([item.id], by: reader)).to be(false)
      context.update_edge(edge.ref, attrs: { level: 1 })
    end
    context.update_node(book.source, attrs: { level: 3 })
    expect(reader.questions.find(question_id).counts.evidence).to eq(0)
    expect(reader.citation(item.id)).to be_nil
    expect(session.citation(item.id)).to eq(item)
  end

  it "filters reference, material, report, assertion and citation grants before totals and validation" do
    item = cite
    withheld = nil
    allow(library).to receive(:allowed_ids).and_wrap_original do |method, **args|
      args[:kind] == withheld ? [] : method.call(**args)
    end
    %i[references materials sources assertions citations].each do |kind|
      withheld = kind
      expect(reader.citation(item.id)).to be_nil
      expect(accepted?([item.id], by: reader)).to be(false)
      expect(reader.questions.to_a.sum { |q| q.counts.evidence }).to eq(0)
      expect { cite }.to raise_error(knowledge::AccessDenied)
    end
    withheld = nil
    expect(reader.citation(item.id)).to eq(item)
  end

  it "rechecks both authority and graph integrity for a selected citation" do
    expect { reader.cite(**input) }.to raise_error(knowledge::AccessDenied)
    expect { processor.cite(**input) }.to raise_error(knowledge::AccessDenied)
    expect(rows.count).to eq(0)
    item = cite
    context.insert_edge(:CONTRADICTS, from: item.ref, to: first.claim)
    expect(session.citation(item.id)).to be_nil
    expect(accepted?([item.id])).to be(false)
    expect { cite }.to raise_error(knowledge::AccessDenied)
    expect(rows.count).to eq(1)
  end

  it "keeps suggestions disabled by default and prevents a draft from qualifying as evidence" do
    disabled = library.bind(viewer("processor"))
    expect { disabled.suggest_citation(**input) }.to raise_error(knowledge::AccessDenied)
    expect { reviewer.suggest_citation(**input) }.to raise_error(knowledge::AccessDenied)
    before = version
    draft = processor.suggest_citation(**input)
    expect(processor.suggest_citation(**input)).to eq(draft)
    expect(draft).to be_a(knowledge::CitationSuggestion)
    expect(draft.actor_id).to eq("processor")
    expect(session.citation_suggestion(draft.id)).to be_nil
    expect(reviewer.citation_suggestions_for(question_id:, claim: first.claim)).to eq([draft])
    expect(reviewer.citations_for(question_id:, claim: first.claim)).to be_empty
    expect(accepted?([draft.id, knowledge::CitationId.new(draft.id.value)], by: reviewer)).to be(false)
    expect(questions.first.lock_version).to eq(before)
    expect(question.counts.evidence).to eq(0)
    expect(graph_totals).to eq([1, 0, 0, before])
    expect { processor.confirm_citation(draft.id) }.to raise_error(knowledge::AccessDenied)
    confirmed = reviewer.confirm_citation(draft.id)
    expect(confirmed.actor_id).to eq("curator")
    expect(confirmed.reference).to eq(draft.reference)
    expect(reviewer.confirm_citation(draft.id)).to eq(confirmed)
    expect(rows.find(confirmed.id.value).suggestion_id).to eq(draft.id.value)
    expect(accepted?([confirmed.id])).to be(true)
    expect(accepted?([draft.id])).to be(false)
    expect(graph_totals).to eq([2, 1, 1, before + 1])
  end

  it "rechecks a suggested attribution on confirmation" do
    draft = processor.suggest_citation(**input)
    library.retired << first.source_revision
    expect { reviewer.confirm_citation(draft.id) }.to raise_error(knowledge::AccessDenied)
    expect(rows.where(draft: false)).to be_empty
  end

  it "keeps protected target links and citation counts out of a less privileged view" do
    input
    restricted = report("private", level: 2)
    item = cite(claim: restricted.claim, stance: :contradicts)
    limited = graph.for(viewer: ReferenceExample::Viewer.new("assistant", 1, true))
    expect(limited.find(item.ref)).to be_nil
    expect(reader.citation(item.id)).to be_nil
    expect(reader.questions.find(question_id).counts.evidence).to eq(0)
    expect { library.bind(limited).cite(**input, claim: restricted.claim) }.to raise_error(knowledge::AccessDenied)
    expect(question.counts.evidence).to eq(1)
  end

  it "rejects a missing actor and isolates citations by project and identity domain" do
    item = cite
    allow(library).to receive(:project?).and_return(true)
    other = library.bind(context, project: :archive)
    expect(other.citation(item.id)).to be_nil
    expect(accepted?([item.id], by: other)).to be(false)
    allow(library).to receive(:current_id).and_return(nil)
    expect { cite }.to raise_error(knowledge::AccessDenied)
    allow(library).to receive(:identity_domain).and_return("changed")
    expect { session.citation(item.id) }.to raise_error(knowledge::AccessDenied)
  end

  it "rechecks evidence after authorization and requires one transaction on the graph connection" do
    input
    before = graph_totals
    allow(library).to receive(:cite?) do
      library.versions[book.id] = book.with(blob_id: "changed")
      true
    end
    expect { cite }.to raise_error(knowledge::AccessDenied)
    expect(graph_totals).to eq(before)
    allow(rows).to receive(:lease_connection).and_return(Object.new)
    expect { cite }.to raise_error(knowledge::AdapterError, /graph connection/)
    expect(graph_totals).to eq(before)
  end

  it "batches references, versions and graph paths for more passages in a question" do
    cite
    statements = []
    counter = ->(*args) { statements << args.last[:sql] if args.last[:sql].start_with?("SELECT") }
    measure = lambda do
      statements.clear
      db.uncached do
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
          reader.citations_for(question_id:, claim: first.claim)
        end
      end
      statements.size
    end
    measure.call
    baseline = measure.call
    4.times do |i|
      volume = file("volume-#{i}")
      context.insert_edge(:PROVIDES, from: first.source, to: volume.ref)
      cite(reference_id: locate(volume, i + 1).id)
    end
    expect(question.counts.evidence).to eq(5)
    expect(library).to receive(:fetch_many).once.and_call_original
    expect(measure.call).to eq(baseline)
  end

  it "preserves the original attribution at the database boundary" do
    item = cite
    expect do
      db.transaction(requires_new: true) { rows.update_all(stance: "contradicts") }
    end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
    expect do
      db.transaction(requires_new: true) { rows.delete_all }
    end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
    expect(session.citation(item.id)).to eq(item)
  end

  it "rolls back the citation, both links, audit and question lock version on failure" do
    input
    before = graph_totals
    allow(library).to receive(:append).and_wrap_original do |method, **args|
      method.call(**args)
      raise "audit failed"
    end
    expect { cite }.to raise_error("audit failed")
    expect(graph_totals).to eq(before)
    allow(ReferenceExample::Policy).to receive(:authorize?).and_wrap_original do |method, request|
      request.type != :SUPPORTS && method.call(request)
    end
    expect { cite }.to raise_error(knowledge::AccessDenied)
    expect(graph_totals).to eq(before)
  end

  it "rechecks the supplying assertion after the citation policy grants the write" do
    input
    before = graph_totals
    hidden = false
    allow(library).to receive(:allowed_ids).and_wrap_original do |method, **args|
      hidden && args[:kind] == :assertions ? [] : method.call(**args)
    end
    allow(library).to receive(:cite?) do
      hidden = true
      true
    end

    expect { cite }.to raise_error(knowledge::AccessDenied)
    expect(graph_totals).to eq(before)
  end

  it "converges on one attributed citation under concurrent retries", :concurrent do
    bound = session
    args = input
    before = version
    ready = Queue.new
    release = Queue.new
    workers = Array.new(2) do
      Thread.new do
        db.connection_pool.with_connection do |connection|
          ready << connection.object_id
          release.pop(timeout: 8)
          bound.cite(**args)
        end
      end
    end
    connections = Array.new(2) { ready.pop(timeout: 5) }
    release.close
    expect(workers.map(&:value).uniq.size).to eq(1)
    expect(connections.compact.uniq.size).to eq(2)
    expect(graph_totals).to eq([1, 1, 1, before + 1])
  ensure
    release&.close
    workers&.each(&:join)
  end
end
