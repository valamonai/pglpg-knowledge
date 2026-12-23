# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Adapters belong to the application. All callbacks receive a viewer-bound
    # context and a project, including lookups made inside a transaction.
    Host = Data.define(:actors, :projects, :sources, :materials, :permissions, :transactions, :audit, :questions,
                       :citations, :assertions, :references, :resolutions, :provenance, :assessments) do
      def initialize(permissions: nil, citations: nil, assertions: nil, references: nil, resolutions: nil,
                     provenance: nil, assessments: nil, **adapters)
        unless permissions.respond_to?(:project?) && permissions.respond_to?(:allowed_ids)
          raise AccessDenied, "a permission adapter is required"
        end

        {
          actors: [:fetch_many], projects: [:fetch_many, :identity_domain],
          sources: [:fetch_many], materials: [:fetch_many],
          transactions: [:transaction], audit: [:append], questions: [:fetch]
        }.each do |name, operations|
          operations.each do |operation|
            next if adapters[name].respond_to?(operation)

            raise ConfigurationError, "#{name} must implement #{operation}"
          end
        end
        if citations.is_a?(PostgresCitations)
          unless references.is_a?(PostgresReferences) && assertions.is_a?(PostgresAssertions) &&
                 adapters[:questions].is_a?(PostgresQuestions)
            raise ConfigurationError, "PostgresCitations requires assertion, reference and question stores"
          end
        elsif !citations.nil? && !citations.respond_to?(:fetch_many)
          raise ConfigurationError, "citations must implement fetch_many"
        end
        if adapters[:questions].is_a?(PostgresQuestions) && !assertions.is_a?(PostgresAssertions)
          raise ConfigurationError, "PostgresQuestions requires PostgresAssertions"
        end
        if assertions
          %i[atomic append lookup attributes current_claim projection].each do |operation|
            raise ConfigurationError, "assertions must implement #{operation}" unless assertions.respond_to?(operation)
          end
          raise ConfigurationError, "actors must implement current_id" unless adapters[:actors].respond_to?(:current_id)
        end
        if references && !references.is_a?(PostgresReferences)
          raise ConfigurationError, "expected a PostgreSQL reference store"
        end
        if resolutions && !(resolutions.is_a?(PostgresResolutions) && citations.is_a?(PostgresCitations))
          raise ConfigurationError, "configure PostgreSQL resolutions and citations together"
        end
        if provenance && !(provenance.is_a?(SourceProvenance) && resolutions.is_a?(PostgresResolutions))
          raise ConfigurationError, "configure source provenance with the resolution store"
        end
        if assessments && !(assessments.is_a?(PostgresAssessments) && assertions.is_a?(PostgresAssertions))
          raise ConfigurationError, "configure PostgreSQL assessments with PostgreSQL assertions"
        end
        super(permissions:, citations:, assertions:, references:, resolutions:, provenance:, assessments:, **adapters)
      end
    end
  end
end
