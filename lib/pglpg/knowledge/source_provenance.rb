# frozen_string_literal: true

module Pglpg
  module Knowledge
    class TraversalLimit < StandardError; end

    # Metadata belongs to the host. A publication may itself be a primary source.
    SourceProfile = Data.define(:publication, :primary, :independence_group, :status, :assessments) do
      def initialize(publication: false, primary: false, independence_group: nil, status: :unknown, assessments: {})
        unless [publication, primary].all? { |flag| [true, false].include?(flag) } &&
               %i[unknown current withdrawn].include?(status)
          raise ArgumentError, "invalid source classification"
        end
        unless independence_group.nil? || (primary && independence_group.is_a?(String) && !independence_group.strip.empty?)
          raise ArgumentError, "only assessed primary sources can have an independence group"
        end
        unless assessments.is_a?(Hash) && assessments.all? { |key, value| key.is_a?(Symbol) && value.is_a?(Symbol) }
          raise ArgumentError, "expected assessment dimensions and findings as symbols"
        end

        super(publication:, primary:, independence_group: independence_group && -independence_group,
              status:, assessments: assessments.dup.freeze)
      end

      def withdrawn? = status == :withdrawn
    end

    class SourceProvenance
      RELATIONS = { derived_from: :DERIVED_FROM, quotes: :QUOTES, revision_of: :REVISION_OF,
                    had_primary_source: :HAD_PRIMARY_SOURCE }.freeze
      UNKNOWN = SourceProfile.new

      def self.declare_on(dsl)
        RELATIONS.each_value { |type| dsl.edge type, from: :MaterialVersion, to: :MaterialVersion }
      end

      def initialize(dimensions: [], &profiles)
        unless dimensions.is_a?(Array) && dimensions.all?(Symbol)
          raise ConfigurationError, "expected assessment dimensions"
        end

        @dimensions = dimensions.uniq.freeze
        @profiles = profiles
        freeze
      end

      def profiles(versions, **scope)
        return {}.freeze if versions.empty?

        records = @profiles ? @profiles.call(**scope, materials: versions.values.freeze) : {}
        raise AdapterError, "expected profiles by version ID" unless records.is_a?(Hash)

        versions.keys.to_h do |id|
          item = records.fetch(id, UNKNOWN)
          unless item.is_a?(SourceProfile) && (item.assessments.keys - @dimensions).empty?
            raise AdapterError, "invalid source profile or disabled dimension"
          end

          [id, item]
        end.freeze
      end
    end

    SourceDependency = Data.define(:version_id, :relation, :upstream_id)
    SourceCounts = Data.define(:reports, :publications, :primary_sources, :independent_sources)
    SourceTrace = Data.define(:versions, :dependencies, :profiles) do
      def counts(reports:)
        publications = versions.values.select { |v| profiles.fetch(v.id).publication }
        primaries = versions.values.select { |v| profiles.fetch(v.id).primary }
        SourceCounts.new(reports, publications.map(&:source).uniq.size, primaries.map(&:source).uniq.size,
                         independent_count(primaries))
      end

      private

      # Treat an unassessed leaf or unresolved cycle as unknown. Distinct
      # documents and absent upstream edges cannot establish independence.
      def independent_count(primaries)
        return if primaries.empty?

        groups = primaries.group_by(&:source).values.map do |items|
          keys = items.map { |item| profiles.fetch(item.id).independence_group }.uniq
          return if keys.length != 1 || keys.first.nil?

          keys.first
        end
        known = primaries.map(&:id).to_set
        parents = dependencies.group_by(&:version_id)
        loop do
          size = known.size
          parents.each do |id, links|
            known << id if links.all? { |link| known.include?(link.upstream_id) }
          end
          break if known.size == size
        end
        groups.uniq.size if known.size == versions.size
      end
    end

    ClaimProvenance = Data.define(:claim, :citations, :trace, :counts)
    DecisionImpact = Data.define(:resolution, :citation_ids, :effective, :latest) do
      def effective? = effective
      def latest? = latest
      def historical? = !effective && !latest
    end
    EvidenceImpact = Data.define(:trace, :citations, :decisions) do
      def claims = citations.map(&:claim).uniq.freeze
    end
  end
end
