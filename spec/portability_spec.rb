# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../examples/historical_research"
require_relative "../examples/financial_reporting"

RSpec.describe "Independent PostgreSQL consumers" do
  let(:url) { ENV.fetch("PGLPG_KNOWLEDGE_DATABASE_URL") }

  before do
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" if ENV["PGLPG_KNOWLEDGE_DATABASE_URL"].to_s.empty?
  end

  it "requires support for each manuscript contributor and retains both through replay" do
    expect { HistoricalResearch.run(url) }.to output(/Two manuscript authors/).to_stdout
  end

  it "keeps a mapped Julian day and its supporting citation through storage and replay" do
    graph = HistoricalResearch::Graph
    PortableHost.run(url, graph) do
      archive = HistoricalResearch::Archive.new(graph, HistoricalResearch::Policy,
                                                 PortableHost::Viewer.new("archivist", 2, true, :archive))
      manuscript = archive.context.insert_node(:Manuscript)
      day = Date.new(1500, 3, 1, Date::JULIAN)
      mapped = Pglpg::Statements::Values.date("1500-03-01", calendar: :julian, precision: :day, gregorian: day)
      statement = { subject: manuscript, property: :dated_on, value: mapped }
      item = archive.submit("calendar", statement, page: 7)
      archive.select(item)

      session = archive.session
      restored = session.reproject(item.assertion_id)
      expect(restored.claim).to eq(item.claim)
      expect(restored.statement.value.to_date.jd).to eq(day.jd)
      session.rebuild_resolutions(item.question_id)
      archive.verify_queue
      fact = session.views(question_id: item.question_id).accepted.sole
      expect(fact.value.to_date.jd).to eq(day.jd)
      expect(fact.value.literal).to eq("1500-03-01")
      expect(fact.citations.sole.id).to eq(item.citation_id)
      expect(archive.submit("second-calendar", statement, page: 9).claim).to eq(item.claim)
    end
  end

  it "separates periods and keeps a restricted restatement from restoring an outdated value" do
    expect { FinancialReview.run(url) }.to output(/2025 question stays open/).to_stdout
  end

  it "denies the wrong project and keeps decision rights separate from ingestion" do
    graph = HistoricalResearch::Graph
    PortableHost.run(url, graph) do
      writer = PortableHost::Viewer.new("cataloguer", 2, true, :archive)
      archive = HistoricalResearch::Archive.new(graph, HistoricalResearch::Policy, writer)
      wrong = writer.with(project: :filings)
      expect { archive.open_for(wrong).questions.count }.to raise_error(Pglpg::Knowledge::AccessDenied)
      statement = { subject: archive.context.insert_node(:Manuscript), property: :written_by,
                    value: archive.context.insert_node(:Historian) }
      item = archive.submit("inventory", statement, page: 2)
      expect { archive.select(item) }.to raise_error(Pglpg::Knowledge::AccessDenied)
      expect(archive.session.resolutions_for(item.question_id)).to be_empty
    end
  end

  it "rejects two different signed amounts for the same year without a partial decision" do
    graph = FinancialReview::Graph
    PortableHost.run(url, graph) do
      reviewer = PortableHost::Viewer.new("controller", 3, true, :filings)
      ledger = FinancialReview::Ledger.new(graph, FinancialReview::Policy, reviewer)
      company = ledger.context.insert_node(:Company)
      first = ledger.filing(company, "first", 2025, "500")
      second = ledger.filing(company, "second", 2025, "700")
      expect { ledger.select(first, second) }.to raise_error(Pglpg::Knowledge::InvalidDecision)
      expect(ledger.session.resolutions_for(first.question_id)).to be_empty
      expect(ledger.session.questions.pending.ids).to eq([first.question_id])
    end
  end
end
