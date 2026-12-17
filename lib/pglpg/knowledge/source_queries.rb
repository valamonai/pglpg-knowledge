# frozen_string_literal: true

module Pglpg
  module Knowledge
    module SourceQueries
      def versions_for(source, max_versions: 100)
        source_read(0, max_versions) { |walk| walk.versions_for(source) }
      end

      def origins_for(version_id, max_depth: 4, max_versions: 100)
        source_read(max_depth, max_versions) do |walk|
          root = source_version(version_id)
          walk.trace([root], direction: :out) if root
        end
      end

      def provenance_for(question_id:, claim:, max_depth: 4, max_versions: 100)
        source_read(max_depth, max_versions) do |walk|
          @scope.fetch(:context).graph.check_ref!(claim, :node)
          question = question_query(evidence: false).find(question_id)
          candidate = question&.candidates&.find { |entry| entry.claim == claim }
          next unless candidate

          items = citations.for_question(question).select { |item| item.claim == claim }.freeze
          trace = walk.trace(items.map { |item| item.reference.material }, direction: :out)
          ClaimProvenance.new(claim, items, trace, trace.counts(reports: candidate.counts.reports))
        end
      end

      def evidence_impact(version_id, max_depth: 4, max_versions: 100)
        source_read(max_depth, max_versions) do |walk|
          root = source_version(version_id)
          next unless root

          trace = walk.trace([root], direction: :in)
          items, batch = citations.for_versions(trace.versions.keys, registry: @registry)
          decisions = items.empty? ? [] : resolutions.impacts(items, batch)
          EvidenceImpact.new(trace, items.freeze, decisions.freeze)
        end
      end

      private

      def source_version(id)
        raise ArgumentError, "expected a version ID" unless id.is_a?(String) && !id.strip.empty?

        materials([id])[id]
      end

      def source_read(max_depth, max_versions)
        authorize!
        raise ConfigurationError, "configure source provenance" unless @host.provenance

        @host.references.transaction(@scope.fetch(:context)) do
          raise AccessDenied unless @host.projects.identity_domain(**@scope) == @domain

          yield SourceTraversal.new(self, @host, @scope, max_depth:, max_versions:)
        end
      end
    end
    private_constant :SourceQueries
  end
end
