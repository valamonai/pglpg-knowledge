# frozen_string_literal: true

require_relative "portable_host"

module HistoricalResearch
  Vocabulary = Pglpg::Statements.define do
    property :written_by do
      subject :Manuscript
      object :Historian
    end
    property :dated_on do
      subject :Manuscript
      datatype :date
    end
  end
  Graph = PortableHost.graph(:archive, Vocabulary, :Manuscript, :Historian)
  Policy = Pglpg::Knowledge.define(vocabulary: Vocabulary) do
    single :dated_on do
      constraint :citation_required, on: :acceptance
    end
    multiple :written_by do
      constraint :citation_required, on: :acceptance
    end
  end

  class Archive < PortableHost::Workspace
    def reviewer?(id) = id == "archivist"
  end

  def self.run(url)
    PortableHost.run(url, Graph) do
      archive = Archive.new(Graph, Policy, PortableHost::Viewer.new("archivist", 2, true, :archive))
      manuscript = archive.context.insert_node(:Manuscript)
      authors = Array.new(2) { archive.context.insert_node(:Historian) }
      first, second = authors.map.with_index do |author, index|
        archive.submit("catalogue-#{index}", { subject: manuscript, property: :written_by, value: author }, page: 12 + index)
      end
      archive.verify_queue
      session = archive.session
      raise "unexpected conflict" unless session.questions.pending.count == 1 && session.questions.summary.conflicting.zero?
      id = first.question_id
      begin
        session.resolve(question_id: id, token: session.review(id).token, action: :accept,
                        claims: [first.claim, second.claim], citation_ids: [first.citation_id])
        raise "missing support accepted"
      rescue Pglpg::Knowledge::InvalidDecision
        raise "partial decision" unless session.resolutions_for(id).empty?
      end
      archive.select(first, second)
      session.reproject(first.assertion_id)
      session.rebuild_resolutions(id)
      archive.verify_queue
      facts = session.views(subject: manuscript, property: :written_by).accepted
      raise "lost a contributor" unless facts.map(&:value).to_set == authors.to_set
      raise "wrong passages" unless facts.map { |f| f.citations.sole.id }.to_set == [first.citation_id, second.citation_id].to_set
      raise "still pending" unless session.questions.reviewed.ids == [id]

      puts "Two manuscript authors accepted with a separate citation for each."
    end
  end
end

HistoricalResearch.run(ENV.fetch("PGLPG_KNOWLEDGE_DATABASE_URL")) if $PROGRAM_NAME == __FILE__
