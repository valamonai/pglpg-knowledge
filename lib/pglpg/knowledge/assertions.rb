# frozen_string_literal: true

module Pglpg
  module Knowledge
    Assertion = Data.define(:assertion_id, :source_revision, :source, :claim, :statement,
                            :fields, :mapping, :actor_id, :activity, :extractor, :created_at)

    class InvalidStatement < ArgumentError
      attr_reader :validation

      def initialize(validation)
        @validation = validation
        super("statement failed ingestion checks")
      end
    end

    class Assertions
      def initialize(session, registry, host, domain, scope)
        @session = session
        @vocabulary = registry.vocabulary
        @host = host
        @store = host.assertions or raise ConfigurationError, "configure an assertion store"
        @scope = scope
        @context = scope.fetch(:context)
        @graph = @context.graph
        @domain = domain
        @partition = { identity_domain: domain, project_key: token(scope.fetch(:project)) }.freeze
      end

      def record(statement:, source_revision:, fields:, mapping:, activity:, extractor:)
        raise ArgumentError, "supply at least one source field" unless fields.is_a?(Array) && !fields.empty?

        fields = fields.map { |field| token(field) }.freeze
        mapping = token(mapping)
        revision = token(source_revision)
        activity = token(activity)
        extractor = token(extractor)
        write do |audit|
          source = source!(revision)
          validation = @session.validate(statement, stage: :ingestion)
          raise InvalidStatement, validation unless validation.valid?

          candidate = validation.statement
          allow_write!(source, candidate, mapping, fields, activity, extractor)
          actor = token(@host.actors.current_id(**@scope))
          storage, attrs = projection(source)
          claim = storage.find_or_create(candidate)
          row, created = @store.append(
            @partition.merge(source_revision: revision, source_id: source.ref.id, claim_id: claim.id,
                             statement_json: Statements::Codec.dump(candidate), mapping:, actor_id: actor,
                             activity:, extractor:, fields:)
          )
          # A retry may run under a new actor/activity. The original stays
          # authoritative. Changed inputs require a new revision or mapping.
          unless row.source_id == source.ref.id && row.claim_id == claim.id &&
                 row.fields == fields && row.extractor == extractor
            raise AccessDenied
          end

          assertion = materialize(row)
          @store.projection.insert(@context, assertion, attrs:) if created
          verify!(assertion, storage)
          audit.call({ action: :assertion_recorded, assertion_id: assertion.assertion_id }.freeze) if created
          assertion
        end
      end

      def find(id, current: false)
        assertion = lookup(id)
        source = source!(assertion.source_revision)
        raise AccessDenied unless source.ref == assertion.source

        storage, = projection(source)
        verify!(assertion, storage)
        return assertion unless current

        target = @store.current_claim(assertion, **@scope)
        return target if target == assertion.claim
        return unless target.is_a?(Ref) && target.node?

        canonical!(storage, target)
        target
      rescue AccessDenied, InvalidRef
        nil
      end

      def reproject(id)
        write do |audit|
          assertion = lookup(id)
          source = source!(assertion.source_revision)
          raise AccessDenied unless source.ref == assertion.source

          allow_write!(source, assertion.statement, assertion.mapping, assertion.fields, assertion.activity, assertion.extractor)
          storage, attrs = projection(source)
          unless @store.projection.endpoints(@context, id)
            @store.projection.insert(@context, assertion, attrs:)
            audit.call({ action: :assertion_reprojected, assertion_id: id }.freeze)
          end
          verify!(assertion, storage)
          assertion
        end
      end

      private

      def token(value)
        unless value.is_a?(String) || value.is_a?(Symbol) || value.is_a?(Integer)
          raise ArgumentError, "expected a stable scalar identifier"
        end
        text = value.to_s
        raise ArgumentError, "expected a nonblank identifier" if text.strip.empty? || text.include?("\0")

        -text
      end

      def write(&operation)
        @session.transaction do |audit|
          @store.atomic(context: @context) do
            raise AccessDenied unless @host.projects.identity_domain(**@scope) == @domain

            @context.trusted_writer
            operation.call(audit)
          end
        end || raise(AdapterError, "host transaction rolled back")
      rescue WriteRejected, NotTrusted, InvalidRef, AccessDenied
        raise AccessDenied, "assertion unavailable", cause: nil
      end

      def source!(revision)
        source = @session.sources([revision])[revision]
        raise AccessDenied unless source.respond_to?(:ref) && source.ref.is_a?(Ref) && source.ref.node? && @context.find(source.ref)

        source
      end

      def allow_write!(source, statement, mapping, fields, activity, extractor)
        permission = @host.permissions
        raise AccessDenied unless permission.respond_to?(:record?)

        granted = permission.record?(**@scope, source:, statement:, mapping:, fields:, activity:, extractor:)
        raise AccessDenied unless granted == true
      end

      def visible!(id)
        ids = @host.permissions.allowed_ids(**@scope, kind: :assertions, ids: [id].freeze)
        raise AccessDenied unless ids == [id]
      end

      def lookup(id)
        raise ArgumentError, "expected an AssertionId" unless id.is_a?(AssertionId)

        visible!(id)
        row = @store.lookup(id, **@partition) or raise AccessDenied
        materialize(row)
      end

      def materialize(row)
        Assertion.new(
          assertion_id: AssertionId.new(row.id), source_revision: -row.source_revision,
          source: @graph.ref(:node, row.source_id), claim: @graph.ref(:node, row.claim_id),
          statement: Statements::Codec.load(row.statement_json, vocabulary: @vocabulary),
          fields: row.fields.map { |field| -field }.freeze, mapping: -row.mapping, actor_id: -row.actor_id,
          activity: -row.activity, extractor: -row.extractor, created_at: row.created_at.dup.freeze
        )
      rescue Statements::ValidationError
        raise AccessDenied, "assertion unavailable", cause: nil
      end

      def projection(source)
        attrs = @store.attributes(**@scope, source:)
        storage = Statements::GraphStorage.new(domain: @domain, node_attrs: attrs.fetch(:claim, {}),
                                               edge_attrs: attrs.fetch(:links, {}))
        [@vocabulary.for(@context, storage:), attrs.fetch(:assertion, {})]
      end

      def canonical!(storage, ref)
        raise AccessDenied unless @context.find(ref)&.label?(:CanonicalStatement)

        storage.find(ref) or raise AccessDenied
      end

      def verify!(assertion, storage)
        visible!(assertion.assertion_id)
        endpoints = @store.projection.endpoints(@context, assertion.assertion_id)
        raise AccessDenied unless endpoints == [assertion.source, assertion.claim]

        record = canonical!(storage, assertion.claim)
        unless @vocabulary.identity_key(record.statement, domain: @domain) ==
               @vocabulary.identity_key(assertion.statement, domain: @domain)
          raise AccessDenied
        end
      end
    end
    private_constant :Assertions
  end
end
