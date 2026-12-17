# frozen_string_literal: true

module Pglpg
  module Knowledge
    class References
      def initialize(session, host, domain, scope, &fetch)
        @session = session
        @store = host.references or raise ConfigurationError, "configure a reference store"
        @host = host
        @fetch = fetch
        @scope = scope
        @context = scope.fetch(:context)
        project = scope.fetch(:project)
        unless [String, Symbol, Integer].any? { |type| project.is_a?(type) } && !project.to_s.strip.empty?
          raise ConfigurationError, "expected a stable project key"
        end

        @partition = { identity_domain: domain, project_key: -project.to_s }.freeze
      end

      def materials(ids)
        @store.transaction(@context) { visible(ids) }
      end

      def find(id)
        raise ArgumentError, "expected a ReferenceId" unless id.is_a?(ReferenceId)

        @store.transaction(@context) do
          next if allowed([id]).empty?

          version = @store.version_id(id, **@partition)
          material = visible([version])[version] if version
          @store.read(@context, material, [id], **@partition).first if material
        end
      end

      def for_version(version_id)
        raise ArgumentError, "expected a version ID" unless version_id.is_a?(String)

        @store.transaction(@context) do
          material = visible([version_id])[version_id]
          next [] unless material

          ids = allowed(@store.ids(material, **@partition))
          @store.read(@context, material, ids, **@partition)
        end
      end

      def locate(material:, selector:)
        unless material.is_a?(MaterialVersion) && selector.is_a?(Selector)
          raise ArgumentError, "expected a material snapshot and selector"
        end
        if !material.pinned? && selector.kind != :whole
          raise ArgumentError, "a passage requires a captured version"
        end

        @session.transaction do |audit|
          @store.transaction(@context, write: true) do
            @context.trusted_writer
            raise AccessDenied unless visible([material.id])[material.id] == material

            permission = @host.permissions
            raise AccessDenied unless permission.respond_to?(:locate?) &&
                                      permission.locate?(**@scope, material:, selector:) == true

            id, created = @store.append(material, selector, **@partition)
            @store.project(id, material, **@scope) if created
            result = find(id)
            raise AccessDenied unless result && result.material == material && result.selector == selector

            audit.call({ action: :reference_created, reference_id: id }.freeze) if created
            result
          end
        end || raise(AdapterError, "host transaction rolled back")
      rescue WriteRejected, NotTrusted, InvalidRef, AccessDenied
        raise AccessDenied, "reference unavailable", cause: nil
      end

      private

      def visible(ids)
        raise AccessDenied unless @host.projects.identity_domain(**@scope) == @partition.fetch(:identity_domain)

        @store.visible(@context, @fetch.call(ids))
      end

      def allowed(ids)
        return [] if ids.empty?

        grants = @host.permissions.allowed_ids(**@scope, kind: :references, ids: ids.freeze)
        raise AccessDenied unless grants.is_a?(Array) && (grants - ids).empty?

        ids & grants
      end
    end
    private_constant :References
  end
end
