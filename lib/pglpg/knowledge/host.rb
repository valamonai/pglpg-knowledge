# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Adapters belong to the application. All callbacks receive a viewer-bound
    # context and a project, including lookups made inside a transaction.
    Host = Data.define(:actors, :projects, :sources, :materials, :permissions, :transactions, :audit, :questions, :citations, :assertions) do
      def initialize(permissions: nil, citations: nil, assertions: nil, **adapters)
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
        unless citations.nil? || citations.respond_to?(:fetch_many)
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
        super(permissions:, citations:, assertions:, **adapters)
      end
    end
  end
end
