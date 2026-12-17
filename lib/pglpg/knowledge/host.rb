# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Adapters belong to the application. All callbacks receive a viewer-bound
    # context and a project, including lookups made inside a transaction.
    Host = Data.define(:actors, :projects, :sources, :materials, :permissions, :transactions, :audit, :questions, :citations) do
      def initialize(permissions: nil, citations: nil, **adapters)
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
        super(permissions:, citations:, **adapters)
      end
    end
  end
end
