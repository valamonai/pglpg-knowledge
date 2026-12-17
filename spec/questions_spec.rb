# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Pglpg::Knowledge::Questions do
  include_context "collection"
  let(:query) { session.questions.pending.for_subject(artwork) }
  let(:unknown) { Pglpg::Knowledge::QuestionId.new("unknown") }

  it "offers stable lookup, counts and lazy pages" do
    paged = query.page(2).per(1)
    expect(paged.to_a).to be_empty
    expect(paged.count).to eq(1)
    expect(paged.find(question.id)).to eq(question)
    expect(paged.find(unknown)).to be_nil
    expect(query.to_a).to eq([question])
    expect(session.questions.for_subject(CollectionExample::Graph.ref(:node, 9)).count).to eq(0)
  end

  it "rejects invalid query inputs before dispatch" do
    expect(catalog).not_to receive(:fetch)
    expect { query.page(0) }.to raise_error(ArgumentError)
    expect { query.per("10") }.to raise_error(ArgumentError)
    expect { query.find(Pglpg::Knowledge::AssertionId.new(question.id.value)) }.to raise_error(ArgumentError)
    expect { query.for_subject(TournamentExample::Graph.ref(:node, 1)) }.to raise_error(ArgumentError)
  end

  it "sends the same viewer, project and filters on all reads" do
    criteria = { state: :pending, subject: artwork }
    scope = { context:, project: :collection }
    expect(catalog).to receive(:fetch).with(**scope, operation: :list, filters: criteria.merge(page: 2, per: 7)).and_return([])
    expect(catalog).to receive(:fetch).with(**scope, operation: :count, filters: criteria).and_return(1)
    expect(catalog).to receive(:fetch).with(**scope, operation: :find, filters: criteria.merge(id: question.id)).and_return(question)
    page = query.page(2).per(7)
    page.to_a
    page.count
    page.find(question.id)
  end

  it "rechecks the viewer on previously built queries" do
    saved = query
    allow(catalog).to receive(:project?).and_return(false)
    expect(catalog).not_to receive(:fetch)
    expect { saved.count }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { saved.to_a }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { saved.find(question.id) }.to raise_error(Pglpg::Knowledge::AccessDenied)
  end

  it "rejects inconsistent adapter responses" do
    allow(catalog).to receive(:fetch).and_return(-1, [question, question], [question, question.with(id: unknown)], question, [Object.new])
    expect { query.count }.to raise_error(Pglpg::Knowledge::AdapterError)
    expect { query.to_a }.to raise_error(Pglpg::Knowledge::AdapterError)
    expect { query.per(1).to_a }.to raise_error(Pglpg::Knowledge::AdapterError)
    expect { query.find(unknown) }.to raise_error(Pglpg::Knowledge::AdapterError)
    expect { query.to_a }.to raise_error(Pglpg::Knowledge::AdapterError)
  end

  it "keeps restricted alternatives out of a viewer-scoped host result" do
    row = Data.define(:id, :conflict)
    observations = [[question.id, "east", :curator]]
    allow(catalog).to receive(:fetch) do |context:, project:, operation:, filters:|
      visible = observations.select { |_, _, viewer| context.viewer == viewer && project == :collection }
      rows = visible.group_by(&:first).map { |id, group| row.new(id, group.map { |item| item[1] }.uniq.size > 1) }
      case operation
      when :list then rows.drop((filters[:page] - 1) * filters[:per]).take(filters[:per])
      when :count then rows.count
      when :find then rows.find { |r| r.id == filters.fetch(:id) }
      end
    end
    page = session.questions.page(1).per(1)
    before = [page.to_a, page.count, page.find(question.id)]
    observations.unshift([unknown, "north", :visitor], [question.id, "west", :visitor])
    expect([page.to_a, page.count, page.find(question.id)]).to eq(before)
    expect(page.find(unknown)).to be_nil
    expect(page.find(question.id).conflict).to be(false)
    observations << [question.id, "west", :curator]
    expect(page.find(question.id).conflict).to be(true)
    expect(page.count).to eq(1)
  end
end
