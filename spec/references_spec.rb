# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../examples/references"

RSpec.describe Pglpg::Knowledge::PostgresReferences do
  before(:context) do
    url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"]
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" if url.to_s.empty?
    ReferenceExample::Database.establish_connection(url)
  end

  after(:context) do
    ReferenceExample::Database.remove_connection if ReferenceExample::Database.connected?
  end

  around do |example|
    if example.metadata[:concurrent]
      db.transaction { ReferenceExample.create! }
      begin
        example.run
      ensure
        db.transaction do
          [events, rows, pins].each { |model| db.lease_connection.drop_table(model.table_name) }
          db.lease_connection.execute("DROP FUNCTION library_passages_immutable()")
          db.lease_connection.execute("DROP FUNCTION library_pins_immutable()")
          graph.storage.drop!
        end
      end
    else
      db.transaction do
        ReferenceExample.create!
        example.run
        raise ActiveRecord::Rollback
      end
    end
  end

  let(:graph) { ReferenceExample::Graph }
  let(:db) { ReferenceExample::Database }
  let(:pins) { ReferenceExample::Pin }
  let(:rows) { ReferenceExample::Passage }
  let(:events) { ReferenceExample::Event }
  let(:library) { ReferenceExample::Library.new }
  let(:context) { graph.for(viewer: ReferenceExample::Viewer.new("curator", 3, true)) }
  let(:session) { library.bind(context) }
  let(:reader) { library.bind(graph.for(viewer: ReferenceExample::Viewer.new("reader", 1, false))) }
  let(:source) { context.insert_node(:Document) }
  let(:book) { file("edition-1") }
  let(:selectors) { Pglpg::Knowledge::Selector }
  let(:passage) { selectors.paragraph(2, page: 17) }
  let(:url) { "https://journal.example/exhibitions/42" }

  def file(id, level: 1)
    library.register(context, id:, source:, kind: :file, blob_id: "blob-#{id}", level:)
  end

  def locate(material = book, selector = passage) = session.locate(material:, selector:)
  def edge(ref, type) = context.match.node(:n, ref:).out(type, :to, edge: :e).return(:e).first.fetch(:e)
  def totals = [pins.count, rows.count, context.match.node(:n, :Reference).count, events.count]

  it "finds a reusable passage, keeps other passages distinct and exposes only opaque graph keys" do
    selection = selectors.quote(exact: "Acquired in 1953", prefix: "Loan. ", suffix: ".", page: 8)
    one = locate(book, selection)
    two = locate
    expect(locate(book, selectors.load(selection.canonical))).to eq(one)
    expect(one.id).to be_a(Pglpg::Knowledge::ReferenceId)
    expect(one.id).not_to eq(two.id)
    expect(reader.reference(one.id)).to eq(one)
    expect(reader.references_for(book.id)).to match_array([one, two])
    expect(context.find(one.ref).properties).to eq(reference_id: one.id.to_s)
    expect(edge(one.ref, :LOCATES).target).to eq(book.ref)
    expect(edge(book.ref, :VERSION_OF).target).to eq(source)
    expect(totals).to eq([1, 2, 2, 2])
    expect(events.pluck(:actor_id, :action).uniq).to eq([%w[curator reference_created]])
    expect(events.first.reference_id).to eq(one.id.to_s)
  end

  it "distinguishes an uncaptured URL from successive article captures at that URL" do
    live = library.register(context, id: "web", source:, kind: :live_url, url:)
    first = library.register(context, id: "first", source:, kind: :capture, url:, retrieved_at: Time.utc(2024),
                             sha256: "a" * 64)
    later = library.register(context, id: "second", source:, kind: :capture, url:, retrieved_at: Time.utc(2025),
                             sha256: "b" * 64)
    expect { locate(live) }.to raise_error(ArgumentError, /captured/)
    expect(locate(live, selectors.whole).material).not_to be_pinned
    old = locate(first)
    expect(reader.references_for(later.id)).to be_empty
    expect(locate(later).id).not_to eq(old.id)
    expect(reader.reference(old.id).material).to eq(first)
    expect(reader.materials([live.id, first.id, later.id]).size).to eq(3)
    expect(totals).to eq([3, 3, 3, 3])
  end

  it "never transfers an earlier reference to a replacement or a reused version ID" do
    original = locate
    replacement = file("edition-2")
    expect(session.references_for(replacement.id)).to be_empty
    expect(locate(replacement).id).not_to eq(original.id)
    library.versions[book.id] = changed = book.with(blob_id: "replacement")
    expect(reader.reference(original.id)).to be_nil
    expect(reader.references_for(book.id)).to be_empty
    expect(reader.materials([book.id])).to be_empty
    expect { locate }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { locate(changed, selectors.page(1)) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(totals).to eq([2, 2, 2, 2])
    library.versions[book.id] = book
    expect(reader.reference(original.id)).to eq(original)
  end

  it "refuses forged snapshots and mismatched source and version nodes before the first pin" do
    other = file("other")
    expect { locate(book.with(blob_id: "forged")) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    [book.with(source: context.insert_node(:Document)), book.with(ref: other.ref), other].each do |invalid|
      library.versions[book.id] = invalid
      expect(reader.materials([book.id])).to be_empty
      expect { locate(book) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    end
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "hides version locators, passages and counts after host permission changes" do
    article = library.register(context, id: "article", source:, kind: :capture, url:,
                               retrieved_at: Time.utc(2025), blob_id: "capture")
    item = locate(article, selectors.quote(exact: "Private note"))
    expect(reader.materials([article.id])[article.id].url).to eq(url)
    expect(reader.references_for(article.id).size).to eq(1)
    library.levels[article.id] = 2
    expect(reader.materials([article.id])).to eq({})
    expect(reader.reference(item.id)).to be_nil
    expect(reader.references_for(article.id)).to eq(reader.references_for("missing"))
    expect(reader.reference(Pglpg::Knowledge::ReferenceId.new(SecureRandom.uuid))).to be_nil
    expect(reader.reference(Pglpg::Knowledge::ReferenceId.new("not-a-uuid"))).to be_nil
    expect { reader.reference(Pglpg::Knowledge::AssertionId.new(1)) }.to raise_error(ArgumentError)
  end

  it "requires visible source, version and both graph links independently of host grants" do
    item = locate
    [edge(item.ref, :LOCATES), edge(book.ref, :VERSION_OF)].each do |link|
      context.update_edge(link.ref, attrs: { level: 2 })
      expect(reader.reference(item.id)).to be_nil
      expect(reader.references_for(book.id)).to be_empty
      expect(reader.materials([book.id])).to be_empty if link.type == :VERSION_OF
      context.update_edge(link.ref, attrs: { level: 1 })
    end
    [item.ref, book.ref, source].each do |ref|
      context.update_node(ref, attrs: { level: 2 })
      expect(reader.reference(item.id)).to be_nil
      expect(reader.references_for(book.id)).to be_empty
      context.update_node(ref, attrs: { level: 1 })
    end
    expect(reader.reference(item.id)).to eq(item)
  end

  it "applies reference restrictions before displaying a list and prevents unauthorized reuse" do
    first = locate
    second = locate(book, selectors.page(12))
    allow(library).to receive(:allowed_ids).and_wrap_original do |method, **args|
      permitted = method.call(**args)
      args[:kind] == :references ? permitted - [second.id] : permitted
    end
    expect(reader.references_for(book.id)).to eq([first])
    expect(reader.reference(second.id)).to be_nil
    expect { locate(book, second.selector) }.to raise_error(Pglpg::Knowledge::AccessDenied, "reference unavailable")
    expect(totals).to eq([1, 2, 2, 2])
  end

  it "keeps reuse project-specific even in a shared identity domain and rechecks revocation" do
    original = locate
    allow(library).to receive(:project?).and_return(true)
    other = library.bind(context, project: :archive)
    expect(other.reference(original.id)).to be_nil
    expect(other.references_for(book.id)).to be_empty
    expect(other.locate(material: book, selector: passage).id).not_to eq(original.id)
    expect(totals).to eq([1, 2, 2, 2])
    allow(library).to receive(:identity_domain).and_return("new")
    expect { other.reference(original.id) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    allow(library).to receive(:project?).and_return(false)
    expect { session.references_for(book.id) }.to raise_error(Pglpg::Knowledge::AccessDenied)
  end

  it "keeps the list query count constant across several visible passages" do
    locate
    statements = []
    counter = ->(*args) { statements << args.last[:sql] if args.last[:sql].start_with?("SELECT") }
    measure = lambda do
      statements.clear
      db.uncached do
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { reader.references_for(book.id) }
      end
      statements.size
    end
    reader.references_for(book.id)
    baseline = measure.call
    6.times { |i| locate(book, selectors.page(i + 1)) }
    expect(library).to receive(:fetch_many).once.and_call_original
    expect(measure.call).to eq(baseline)
  end

  it "checks the material again before committing an operation" do
    allow(library).to receive(:locate?) do
      library.versions[book.id] = book.with(blob_id: "changed")
      true
    end
    expect { locate }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "refuses untrusted writing, missing host permission and a rejected graph link" do
    expect { reader.locate(material: book, selector: passage) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    allow(library).to receive(:locate?).and_return(false)
    expect { locate }.to raise_error(Pglpg::Knowledge::AccessDenied)
    allow(library).to receive(:locate?).and_call_original
    allow(ReferenceExample::Policy).to receive(:authorize?).and_wrap_original do |policy, request|
      request.type != :LOCATES && policy.call(request)
    end
    expect { locate }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(totals).to eq([0, 0, 0, 0])
  end

  it "does not resolve a reference through a different target or ambiguous graph path" do
    original = locate
    other = file("other")
    context.insert_edge(:LOCATES, from: original.ref, to: other.ref)
    expect(reader.reference(original.id)).to be_nil
    expect(reader.references_for(book.id)).to be_empty
    expect { locate }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect(totals).to eq([1, 1, 1, 1])
  end

  it "compares full selector bytes on digest reuse and enforces append-only rows" do
    original = locate
    allow(Digest::SHA256).to receive(:hexdigest).and_call_original
    allow(Digest::SHA256).to receive(:hexdigest).with(selectors.page(3).canonical).and_return(rows.first.selector_digest)
    expect { locate(book, selectors.page(3)) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { db.transaction(requires_new: true) { pins.delete_all } }.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
    expect do
      db.transaction(requires_new: true) { rows.update_all(selector_json: "changed") }
    end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
    expect(reader.reference(original.id)).to eq(original)
  end

  it "rolls back pins, passages, graph projections and audit in a caller transaction" do
    allow(library).to receive(:append).and_wrap_original do |method, **args|
      method.call(**args)
      raise "audit failed"
    end
    expect { locate }.to raise_error("audit failed")
    expect(totals).to eq([0, 0, 0, 0])
    allow(rows).to receive(:lease_connection).and_return(Object.new)
    expect { locate }.to raise_error(Pglpg::Knowledge::AdapterError, /graph connection/)
  end

  it "converges on one reference during concurrent creation", :concurrent do
    bound = session
    input = { material: book, selector: passage }
    ready = Queue.new
    release = Queue.new
    allow(library).to receive(:locate?).and_wrap_original do |method, **args|
      ready << db.lease_connection.object_id
      release.pop(timeout: 8)
      method.call(**args)
    end
    workers = Array.new(2) do
      Thread.new { db.connection_pool.with_connection { bound.locate(**input) } }
    end
    connections = Array.new(2) { ready.pop(timeout: 5) }
    release.close
    expect(workers.map(&:value).uniq.size).to eq(1)
    expect(connections.compact.uniq.size).to eq(2)
    expect(totals).to eq([1, 1, 1, 1])
  ensure
    release&.close
    workers&.each(&:join)
  end
end
