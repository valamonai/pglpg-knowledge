# frozen_string_literal: true

require_relative "portable_host"

module FinancialReview
  Vocabulary = Pglpg::Statements.define do
    property :revenue do
      subject :Company
      datatype :quantity
      unit :usd, conversions: { thousand_usd: 1000 }
      qualifier :year_ending, :date, scope: :required
    end
  end
  Graph = PortableHost.graph(:filings, Vocabulary, :Company)
  Policy = Pglpg::Knowledge.define(vocabulary: Vocabulary) do
    single :revenue do
      constraint :citation_required, on: %i[acceptance publishing]
    end
  end

  class Ledger < PortableHost::Workspace
    def reviewer?(id) = id == "controller"

    def filing(company, key, year, amount, unit: :usd, level: 1)
      value = Pglpg::Statements::Values.quantity(amount, unit:)
      statement = { subject: company, property: :revenue, value:, qualifiers: { year_ending: Date.new(year, 12, 31) } }
      submit(key, statement, page: 6, level:)
    end
  end

  def self.run(url)
    PortableHost.run(url, Graph) do
      ledger = Ledger.new(Graph, Policy, PortableHost::Viewer.new("controller", 3, true, :filings))
      company = ledger.context.insert_node(:Company)
      first = ledger.filing(company, "annual-v1", 2024, "1250000")
      duplicate = ledger.filing(company, "summary-v1", 2024, "1250", unit: :thousand_usd)
      later = ledger.filing(company, "annual-v2", 2025, "1250000")
      raise "unit or period error" unless duplicate.claim == first.claim && later.question_id != first.question_id
      session = ledger.session
      ledger.verify_queue
      raise "periods combined" unless session.questions.pending.count == 2
      original = ledger.select(first, duplicate)
      corrected = ledger.filing(company, "restated-v1", 2024, "1240000", level: 3)
      ledger.verify_queue
      raise "missing conflict" unless session.questions.summary.conflicting == 1 && session.questions.pending.count == 2
      ledger.select(corrected, action: :replace, reason: "Signed restatement supersedes the original")
      id = first.question_id
      session.rebuild_resolutions(id)
      ledger.verify_queue
      raise "wrong open period" unless session.questions.pending.ids == [later.question_id]
      views = session.views(question_id: id)
      raise "lost original" unless views.accepted(as_of: original.decided_at).sole.citations.size == 2
      raise "wrong standing value" unless views.accepted.sole.value.amount == 1_240_000
      reader = ledger.open_for(PortableHost::Viewer.new("analyst", 1, false, :filings))
      raise "superseded value leaked" unless reader.views(question_id: id).accepted.empty?

      puts "2024 revenue restated with evidence. The 2025 question stays open."
    end
  end
end

FinancialReview.run(ENV.fetch("PGLPG_KNOWLEDGE_DATABASE_URL")) if $PROGRAM_NAME == __FILE__
