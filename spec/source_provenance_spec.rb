# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../examples/provenance"

RSpec.describe Pglpg::Knowledge::SourceProfile do
  it "keeps assessments optional and separate, with no inferred score" do
    expect(described_class.new.assessments).to be_empty
    expect(described_class.new.independence_group).to be_nil
    findings = { authenticity: :checked, reliability: :unknown }
    profile = described_class.new(assessments: findings)
    findings.clear
    expect(profile.assessments).to eq(authenticity: :checked, reliability: :unknown)
    expect(profile.assessments).to be_frozen
    expect(profile).not_to respond_to(:score)
    expect { described_class.new(assessments: { score: 0.99 }) }.to raise_error(ArgumentError)
    expect { described_class.new(independence_group: "team-a") }.to raise_error(ArgumentError)
    expect { described_class.new(primary: true, independence_group: " ") }.to raise_error(ArgumentError)
    expect { described_class.new(status: :wrong) }.to raise_error(ArgumentError)
  end

  it "requires explicit host configuration" do
    session = CollectionExample.session
    expect { session.origins_for("version") }.to raise_error(Pglpg::Knowledge::ConfigurationError)
    expect { Pglpg::Knowledge::SourceProvenance.new(dimensions: "reliability") }
      .to raise_error(Pglpg::Knowledge::ConfigurationError)
  end
end

RSpec.describe Pglpg::Knowledge::SourceProvenance do
  before(:context) do
    url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"]
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" if url.to_s.empty?
    ProvenanceExample::Database.establish_connection(url)
  end

  after(:context) do
    ProvenanceExample::Database.remove_connection if ProvenanceExample::Database.connected?
  end

  around do |example|
    ProvenanceExample::Database.transaction do
      DecisionExample.create!
      example.run
      raise ActiveRecord::Rollback
    end
  end

  let(:knowledge) { Pglpg::Knowledge }
  let(:graph) { ProvenanceExample::Graph }
  let(:context) { graph.for(viewer: ReferenceExample::Viewer.new("curator", 3, true)) }
  let(:library) { ProvenanceExample::Library.new }
  let(:session) do
    library.actors.register(context)
    library.bind(context)
  end
  let(:reader) { library.bind(graph.for(viewer: ReferenceExample::Viewer.new("guest", 1, false))) }
  let(:art) { context.insert_node(:Artwork) }
  let(:article) { document("article", publication: true) }
  let(:origin) { document("interview", primary: true, status: :current) }
  let(:report) { add_report("card", article) }
  let(:claim) { report.claim }
  let(:id) do
    report
    session.questions.for_subject(art).to_a.first.id
  end
  let(:citation) { cite(report, article) }

  def document(key, **options) = library.document(context, key, **options)
  def link(type, version, source, **options) = library.link(context, type, version, source, **options)
  def add_report(key, material, **options) = CitationExample.report(context, library, session, art, key, material:, **options)
  def provenance(by = session, **options) = by.provenance_for(question_id: id, claim:, **options)

  def cite(item, material, target: item.claim, stance: :supports, page: 1)
    passage = session.locate(material:, selector: knowledge::Selector.page(page))
    session.cite(question_id: id, claim: target, supplied_by: item.assertion_id, reference_id: passage.id, stance:)
  end

  def decide(action, claims: [], citations: [], reason: nil)
    session.resolve(question_id: id, token: session.review(id).token, action:, claims:,
                    citation_ids: citations.map(&:id), reason:)
  end

  it "separates reports, publications and primary sources without assuming independence" do
    primary, question, candidate, citations = ProvenanceExample.fixture(context, library, session)
    result = session.provenance_for(question_id: question, claim: candidate)
    expect(result.counts).to eq(knowledge::SourceCounts.new(5, 5, 1, nil))
    expect(result.trace.dependencies.map(&:relation)).to eq([:quotes] * 5)
    expect(result.trace.versions.size).to eq(6)
    expect(result.citations).to match_array(citations)
    expect(session.evidence_impact(primary.id).claims).to eq([candidate])

    library.profiles[primary.id] = library.profiles.fetch(primary.id).with(independence_group: "interview")
    expect(session.provenance_for(question_id: question, claim: candidate).counts.independent_sources).to eq(1)
  end

  it "starts at visible, confirmed attributions and preserves both stances" do
    expect(provenance.counts).to eq(knowledge::SourceCounts.new(1, 0, 0, nil))
    expect(provenance.trace.versions).to be_empty
    citation
    counter = cite(report, article, stance: :contradicts, page: 2)
    expect(provenance.citations).to contain_exactly(citation, counter)
    expect(provenance.counts.publications).to eq(1)
    expect(session.provenance_for(question_id: id, claim: art)).to be_nil
    expect(session.evidence_impact(article.id).decisions).to be_empty
  end

  it "looks up distinct versions and walks quotes, derivations, revisions and primary sources in both directions" do
    citation
    previous = document("previous", source: article.source, publication: true)
    transcript = document("transcript")
    link(:REVISION_OF, article, previous)
    link(:DERIVED_FROM, previous, transcript)
    link(:HAD_PRIMARY_SOURCE, transcript, origin)
    link(:QUOTES, article, origin)
    expect(session.versions_for(article.source)).to contain_exactly(article, previous)
    trace = provenance.trace
    expect(trace.versions.values).to contain_exactly(article, previous, transcript, origin)
    expect(trace.dependencies.map(&:relation)).to contain_exactly(:revision_of, :derived_from, :had_primary_source, :quotes)
    expect(trace.dependencies).to include(knowledge::SourceDependency.new(previous.id, :derived_from, transcript.id))
    expect(provenance.counts.publications).to eq(1)
    expect(session.origins_for(article.id)).to eq(trace)
    impact = session.evidence_impact(origin.id)
    expect(impact.trace.dependencies).to match_array(trace.dependencies)
    expect(impact.citations).to eq([citation])
    expect(impact.claims).to eq([claim])
    expect(session.evidence_impact(article.id).trace.versions.keys).to eq([article.id])
  end

  it "counts assessed primary groups only when every visible branch has an assessed origin" do
    citation
    other = document("second", primary: true, independence_group: "shared")
    link(:QUOTES, article, origin)
    link(:QUOTES, article, other)
    expect(provenance.counts).to eq(knowledge::SourceCounts.new(1, 1, 2, nil))
    library.profiles[origin.id] = library.profiles.fetch(origin.id).with(independence_group: "shared")
    expect(provenance.counts.independent_sources).to eq(1)
    library.profiles[origin.id] = library.profiles.fetch(origin.id).with(independence_group: "separate")
    expect(provenance.counts.independent_sources).to eq(2)
    link(:DERIVED_FROM, article, document("unassessed"))
    expect(provenance.counts.independent_sources).to be_nil
  end

  it "returns only enabled host assessments for visible versions" do
    doc = document("copy", assessments: { authenticity: :checked, reliability: :unassessed })
    expect(session.origins_for(doc.id).profiles.fetch(doc.id).assessments).to include(authenticity: :checked)
    library.profiles[doc.id] = knowledge::SourceProfile.new(assessments: { completeness: :partial })
    expect { session.origins_for(doc.id) }.to raise_error(knowledge::AdapterError)
    library.profiles.clear
    expect(session.origins_for(doc.id).profiles.fetch(doc.id).status).to eq(:unknown)
  end

  it "terminates on parallel edges and cycles and treats depth as shortest visible distance" do
    a = document("a")
    b = document("b")
    2.times { link(:QUOTES, article, a) }
    link(:DERIVED_FROM, a, b)
    link(:QUOTES, b, article)
    link(:QUOTES, article, b)
    result = session.origins_for(article.id, max_depth: 1, max_versions: 3)
    expect(result.versions.values).to contain_exactly(article, a, b)
    expect(result.dependencies.size).to eq(4)
    expect(session.evidence_impact(article.id).trace.dependencies).to match_array(result.dependencies)
    expect(result.versions).to be_frozen
    expect(result.dependencies).to be_frozen
  end

  it "fails explicitly on genuine overflow without reporting a partial total" do
    link(:QUOTES, article, origin)
    expect { session.origins_for(article.id, max_depth: 0) }.to raise_error(knowledge::TraversalLimit)
    expect { session.evidence_impact(origin.id, max_versions: 1) }.to raise_error(knowledge::TraversalLimit)
    expect(session.origins_for(origin.id, max_depth: 0).versions.values).to eq([origin])
    expect { session.origins_for(article.id, max_depth: 9) }.to raise_error(ArgumentError)
    expect { session.origins_for(article.id, max_versions: 0) }.to raise_error(ArgumentError)
    expect { session.origins_for(article.id, max_versions: 251) }.to raise_error(ArgumentError)
    expect { session.evidence_impact(nil) }.to raise_error(ArgumentError)
    document("other", source: article.source)
    expect { session.versions_for(article.source, max_versions: 1) }.to raise_error(knowledge::TraversalLimit)
  end

  it "never crosses a restricted version or exposes it in counts, depth probes or totals" do
    citation
    middle = document("private", publication: true, level: 3)
    link(:QUOTES, article, middle)
    link(:DERIVED_FROM, middle, origin)
    expect(provenance.counts).to eq(knowledge::SourceCounts.new(1, 2, 1, nil))
    result = provenance(reader, max_versions: 1, max_depth: 0)
    expect(result.counts).to eq(knowledge::SourceCounts.new(1, 1, 0, nil))
    expect(result.trace.versions.values).to eq([article])
    expect(result.trace.profiles.keys).to eq([article.id])
    expect(reader.evidence_impact(origin.id, max_depth: 0).claims).to be_empty
    expect(reader.versions_for(middle.source)).to be_empty
    expect(reader.origins_for(middle.id)).to be_nil
    expect(reader.evidence_impact(middle.id)).to be_nil
    expect(reader.evidence_impact("missing")).to be_nil
  end

  it "rechecks edge visibility, project grants and host-only material restrictions at every hop" do
    citation
    bridge = document("bridge")
    link(:QUOTES, article, bridge, level: 3)
    edge = link(:DERIVED_FROM, bridge, origin)
    expect(provenance(reader).trace.versions.values).to eq([article])
    expect(reader.evidence_impact(origin.id).claims).to be_empty
    library.dependencies.delete(edge)
    expect(provenance.trace.versions.values).to contain_exactly(article, bridge)
    expect(session.evidence_impact(origin.id, max_depth: 0).claims).to be_empty
    library.dependencies << edge
    library.levels[bridge.id] = 4
    expect(provenance(max_depth: 0).trace.versions.values).to eq([article])
    expect(session.evidence_impact(origin.id, max_versions: 1).claims).to be_empty
    allow(library).to receive(:project?).and_return(false)
    expect { session.evidence_impact(origin.id) }.to raise_error(knowledge::AccessDenied)
  end

  it "filters project-hidden results before the limit, even across graph pages" do
    hidden = document("a", source: origin.source)
    edge = link(:QUOTES, article, hidden)
    link(:QUOTES, article, origin)
    library.dependencies.delete(edge)
    library.levels[hidden.id] = 4
    allow(Pglpg.configuration).to receive(:max_rows).and_return(1)
    expect(session.versions_for(origin.source, max_versions: 1)).to eq([origin])
    expect(session.origins_for(article.id, max_versions: 2).versions.values).to contain_exactly(article, origin)
  end

  it "fails closed on malformed edge grants and changed immutable material bindings" do
    citation
    link(:QUOTES, article, origin)
    allow(library).to receive(:allowed_ids).and_call_original
    allow(library).to receive(:allowed_ids).with(hash_including(kind: :dependencies)).and_return([origin.ref])
    expect { session.origins_for(article.id) }.to raise_error(knowledge::AccessDenied)
    library.versions[article.id] = article.with(blob_id: "replacement")
    expect(session.origins_for(article.id)).to be_nil
    expect(session.evidence_impact(article.id)).to be_nil
  end

  it "tracks the exact citation selection after withdrawal, request, replacement and revocation" do
    link(:QUOTES, article, origin)
    citation
    replacement = document("independent", primary: true)
    alternative = add_report("second", replacement)
    support = cite(alternative, replacement)
    ignored = cite(report, article, page: 2)
    acceptance = decide(:accept, claims: [claim], citations: [citation])
    request = decide(:request_evidence, citations: [ignored], reason: "Check the transcript")
    library.profiles[origin.id] = library.profiles.fetch(origin.id).with(status: :withdrawn)
    library.revision += 1
    impact = session.evidence_impact(origin.id)
    expect(impact.trace.profiles.fetch(origin.id)).to be_withdrawn
    expect(impact.decisions.map(&:resolution)).to eq([acceptance, request])
    expect(impact.decisions.first).to be_effective
    expect(impact.decisions.first).not_to be_latest
    expect(impact.decisions.last).to be_latest
    expect(impact.decisions.last).not_to be_effective
    expect(impact.decisions.map(&:citation_ids)).to eq([[citation.id], [ignored.id]])
    updated = decide(:replace, claims: [alternative.claim], citations: [support], reason: "New record")
    old = session.evidence_impact(origin.id)
    expect(old.decisions).to all(be_historical)
    expect(old.claims).to eq([claim])
    expect(session.evidence_impact(replacement.id).decisions.first).to be_effective
    decide(:revoke)
    expect(session.evidence_impact(replacement.id).decisions.first).to be_historical
    expect(session.review(id).effective).to be_nil
    expect(session.resolutions_for(id).first(3)).to eq([acceptance, request, updated])
  end

  it "never restores an earlier answer when a replacement becomes restricted" do
    citation
    rival = add_report("rival", origin)
    support = cite(rival, origin)
    decide(:accept, claims: [claim], citations: [citation])
    updated = decide(:replace, claims: [rival.claim], citations: [support], reason: "Check complete")
    allow(library).to receive(:allowed_ids).and_wrap_original do |original, **args|
      grants = original.call(**args)
      args[:kind] == :resolutions ? grants - [updated.id] : grants
    end
    expect(session.evidence_impact(article.id).decisions).to be_empty
    expect(session.evidence_impact(origin.id).decisions).to be_empty
  end

  it "reuses the authorized question, assertion and reference inputs across five affected decisions" do
    decisions = 5.times.map do |n|
      subject = context.insert_node(:Artwork)
      item = CitationExample.report(context, library, session, subject, "card-#{n}", material: article)
      key = session.questions.for_subject(subject).to_a.first.id
      ref = session.locate(material: article, selector: knowledge::Selector.page(1))
      support = session.cite(question_id: key, claim: item.claim, supplied_by: item.assertion_id,
                             reference_id: ref.id, stance: :supports)
      session.resolve(question_id: key, action: :accept, token: session.review(key).token,
                      claims: [item.claim], citation_ids: [support.id])
    end
    queries = []
    observer = lambda do |*args|
      sql = args.last[:sql]
      queries << sql.scan(/FROM "(library_\w+)"/).flatten if sql.start_with?("SELECT")
    end
    result = ProvenanceExample::Database.uncached do
      ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { session.evidence_impact(article.id) }
    end
    expect(result.claims.size).to eq(5)
    expect(result.decisions.map(&:resolution)).to match_array(decisions)
    expect(result.decisions).to all(be_effective)
    tables = queries.flatten
    %w[library_questions library_memberships library_contributions library_assertions].each do |table|
      expect(tables.count(table)).to eq(1)
    end
    expect(queries).to include(contain_exactly("library_contributions", "library_memberships"))
    expect(tables.count("library_attributions")).to eq(2)
  end

  it "rechecks selected evidence outside the impact trace and excludes unused citations" do
    citation
    extra = cite(report, article, page: 2)
    related = add_report("related", origin)
    independent = cite(related, origin, target: claim)
    chosen = decide(:accept, claims: [claim], citations: [citation, independent])
    impact = session.evidence_impact(article.id)
    expect(impact.citations).to contain_exactly(citation, extra)
    expect(impact.decisions.first.citation_ids).to eq([citation.id])
    expect(impact.decisions.first.resolution).to eq(chosen)
    library.levels[origin.id] = 4
    expect(session.evidence_impact(article.id).decisions).to be_empty
  end

  it "excludes a suggestion from both directions until the reviewer confirms it" do
    item = report
    processor = graph.for(viewer: ReferenceExample::Viewer.new("processor", 3, true))
    proposed = library.bind(processor, suggestions: true)
    passage = session.locate(material: article, selector: knowledge::Selector.page(1))
    draft = proposed.suggest_citation(question_id: id, claim:, supplied_by: item.assertion_id,
                                     reference_id: passage.id, stance: :supports)
    expect(provenance.citations).to be_empty
    expect(session.evidence_impact(article.id).claims).to be_empty
    confirmed = library.bind(context, suggestions: true).confirm_citation(draft.id)
    expect(provenance.citations).to eq([confirmed])
    expect(session.evidence_impact(article.id).claims).to eq([claim])
  end

  it "omits restricted citations, dependent claims and decisions under current permissions" do
    citation
    decide(:accept, claims: [claim], citations: [citation])
    allow(library).to receive(:allowed_ids).and_wrap_original do |original, **args|
      grants = original.call(**args)
      args[:kind] == :citations ? [] : grants
    end
    expect(provenance.citations).to be_empty
    result = session.evidence_impact(article.id)
    expect(result.citations).to be_empty
    expect(result.claims).to be_empty
    expect(result.decisions).to be_empty
  end
end
