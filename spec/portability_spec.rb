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
