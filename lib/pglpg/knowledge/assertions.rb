# frozen_string_literal: true

module Pglpg
  module Knowledge
    Assertion = Data.define(:assertion_id, :source_revision, :source, :claim, :statement,
                            :fields, :mapping, :actor_id, :activity, :extractor, :created_at,
                            :event_at, :observed_through, :stance, :confidence, :observed_at,
                            :locators, :import_key, :metadata) do
      alias recorded_at created_at

      def initialize(stance: nil, confidence: nil, observed_at: nil, locators: [].freeze,
                     import_key: nil, metadata: {}.freeze, **attributes)
        super(stance:, confidence:, observed_at:, locators:, import_key:, metadata:, **attributes)
      end
    end

    class InvalidStatement < ArgumentError
      attr_reader :validation

      def initialize(validation)
        @validation = validation
        super("statement failed ingestion checks")
      end
    end

    class Assertions
      OBSERVATION_FIELDS = %i[stance confidence observed_at locators import_key metadata].freeze
      REQUIRED_FIELDS = %i[statement mapping fields activity extractor].freeze
      OPTIONAL_FIELDS = (%i[event_at observed_through] + OBSERVATION_FIELDS).freeze

      def initialize(session, registry, host, domain, scope, batch: false)
        @batch = batch
        @session = session
        @vocabulary = registry.vocabulary
        @host = host
        @questions = host.questions if host.questions.is_a?(PostgresQuestions)
        @store = host.assertions or raise ConfigurationError, "configure an assertion store"
        @scope = scope
        @context = scope.fetch(:context)
        @graph = @context.graph
        @domain = domain
        @partition = { identity_domain: domain, project_key: token(scope.fetch(:project)) }.freeze
      end

      def record(source_revision:, **attributes)
        revision = token(source_revision)
        prepared = prepare_record(**attributes)
        write do |audit|
          source = source!(revision)
          item, storage, created, attrs, row = append_record(source, revision, prepared)
          @store.projection.insert(@context, item, attrs:) if created
          verify!(item, storage, row:)
          index_and_audit(item, storage, created, audit)
        end
      end

      # Default PostgreSQL projections verify the recorded batch together.
      # Custom stores retain the scalar recording path.
      def record_many(source_revision:, records:)
        raise ArgumentError, "expected 1 to 100 records" unless records.is_a?(Array) && records.size.between?(1, 100)

        unless records.all? do |row|
          row.is_a?(Hash) && (REQUIRED_FIELDS - row.keys).empty? &&
            (row.keys - REQUIRED_FIELDS - OPTIONAL_FIELDS).empty?
        end
          raise ArgumentError, "expected assertion attributes per record"
        end
        revision = token(source_revision)
        write do |audit|
          if batchable?(records)
            source = source!(revision)
            prepared = records.map { |row| prepare_batch_row(source, **row) }
            items = insert_batch(source, revision, prepared, audit)
          end
          items ||= append_batch(source || source!(revision), revision, records, audit) if batch_store? && records.size > 1
          items || records.map { |row| record(**row, source_revision: revision) }
        end
      end

      def find(id, current: false)
        assertion = lookup(id)
        source = source!(assertion.source_revision)
        raise AccessDenied unless source.ref == assertion.source

        storage, = projection(source, read: true)
        verify!(assertion, storage)
        return assertion unless current

        resolve(assertion, storage).ref
      rescue AccessDenied, InvalidRef
        nil
      end

      # History checks the original source and the claim considered at that
      # time. A later redirect must not rewrite the reviewer's inputs.
      def snapshot_pairs(considered)
        verified = {}
        each_verified(considered.keys, historical: considered) do |assertion, record|
          verified[assertion.assertion_id] = [assertion, record] if considered[assertion.assertion_id] == record.ref
        end
        verified if verified.size == considered.size
      end

      def each_current(ids, &block)
        each_verified(ids, historical: nil, &block)
      end

      def each_original(ids, &block)
        each_verified(ids, historical: :original, &block)
      end

      def each_reviewable(ids)
        return if ids.empty?

        store = @host.assessments
        rejected = if store
                     store.verdicts(ids, context: @context, **@partition)
                          .filter_map { |row| AssertionId.new(row.assertion_id) if row.status == "rejected" }
                   else
                     []
                   end
        each_current(ids - rejected) do |assertion, claim|
          yield assertion, claim
        end
      end

      def each_verified(ids, historical:, &block)
        return if ids.empty?

        policy = @host.permissions
        if policy.respond_to?(:with_assertion_read)
          policy.with_assertion_read(**@scope) { verify_many(ids, historical:, &block) }
        else
          verify_many(ids, historical:, &block)
        end
      end

      def verify_many(ids, historical:)
        rows = permitted_rows(ids.freeze)
        sources = @session.sources(rows.map(&:source_revision))
        rows.select! { |row| sources.key?(row.source_revision) }
        projection = @store.projection
        edges = projection.endpoints_many(@context, rows.map(&:id)) if projection.respond_to?(:endpoints_many)
        statements = {}
        refs = {}
        inputs = rows.filter_map do |row|
          materialize(row, statements:, refs:)
        rescue AccessDenied, InvalidRef
          nil
        end
        claims = {}
        preload(inputs, edges, claims, historical) if @batch && projection.instance_of?(KeyedEdges)
        identities = {}
        inputs.each do |assertion|
          pair = visible_pair(assertion, sources[assertion.source_revision], edges, claims, identities, historical)
          yield(*pair) if pair
        end
      end

      def permitted_rows(ids)
        if row_permissions?
          rows = @store.lookup_many(ids, context: @context, **@partition).to_a
          return filter_rows(rows)
        end

        allowed = @host.permissions.allowed_ids(**@scope, kind: :assertions, ids:)
        raise AccessDenied unless allowed.is_a?(Array) && (allowed - ids).empty?

        @store.lookup_many(allowed, context: @context, **@partition).to_a
      end

      # An optional policy can filter the rows already fetched in the active
      # partition. Only persisted row objects from the store reach verification.
      def filter_rows(rows)
        allowed = @host.permissions.allowed_assertion_rows(**@scope, rows: rows.freeze)
        raise AccessDenied unless allowed.is_a?(Array) && (allowed - rows).empty?

        rows & allowed
      end

      def row_permissions?
        @store.instance_of?(PostgresAssertions) && @host.permissions.respond_to?(:allowed_assertion_rows)
      end

      private :each_verified, :verify_many, :permitted_rows, :filter_rows, :row_permissions?

      def reproject(id)
        write do |audit|
          assertion = lookup(id)
          source = source!(assertion.source_revision)
          raise AccessDenied unless source.ref == assertion.source

          allow_write!(source, assertion.statement, assertion.mapping, assertion.fields, assertion.activity, assertion.extractor,
                       **assertion.to_h.slice(:event_at, :observed_through).compact)
          allow_observation!(source, assertion.statement, assertion.to_h.slice(*OBSERVATION_FIELDS))
          storage, attrs = projection(source)
          unless @store.projection.endpoints(@context, id)
            @store.projection.insert(@context, assertion, attrs:)
            audit.call({ action: :assertion_reprojected, assertion_id: id }.freeze)
          end
          verify!(assertion, storage)
          if index(assertion, storage)
            audit.call({ action: :question_reindexed, assertion_id: id }.freeze)
          end
          assertion
        end
      end

      private

      def prepare_record(statement:, fields:, mapping:, activity:, extractor:, event_at: nil, observed_through: nil,
                         stance: nil, confidence: nil, observed_at: nil, locators: [], import_key: nil, metadata: {})
        times = { event_at: instant(event_at), observed_through: instant(observed_through) }.freeze
        observation = normalize_observation(stance:, confidence:, observed_at:, locators:, import_key:, metadata:)
        raise ArgumentError, "supply at least one source field" unless fields.is_a?(Array) && !fields.empty?

        [statement, { fields: fields.map { |field| token(field) }.freeze, mapping: token(mapping),
                      activity: token(activity), extractor: token(extractor) }, times, observation]
      end

      def append_record(source, revision, prepared)
        statement, fields, times, observation = prepared
        validation = @session.validate(statement, stage: :ingestion)
        raise InvalidStatement, validation unless validation.valid?

        candidate = validation.statement
        allow_write!(source, candidate, *fields.values_at(:mapping, :fields, :activity, :extractor), **times.compact)
        allow_observation!(source, candidate, observation)
        actor = token(@host.actors.current_id(**@scope))
        storage, attrs = projection(source)
        claim = storage.find_or_create(candidate)
        encoded = Statements::Codec.dump(candidate)
        row, created = @store.append(
          @partition.merge(source_revision: revision, source_id: source.ref.id, claim_id: claim.id,
                           statement_json: encoded, actor_id: actor, **fields, **times, **observation)
        )
        # Preserve the actor and activity of the first import on retry.
        unless row.source_revision == revision && row.source_id == source.ref.id && row.claim_id == claim.id &&
               fields.except(:activity).merge(times).all? { |key, value| row.public_send(key) == value } &&
               stored_observation(row) == observation
          raise AccessDenied
        end

        [materialize(row, statements: { encoded => candidate }, observation:), storage, created, attrs, row]
      end

      def append_batch(source, revision, records, audit)
        items = records.map { |row| append_record(source, revision, prepare_record(**row)) }
        inserted = items.filter_map do |item, _, created, attrs|
          next unless created

          { type: :ASSERTS, from: item.source, to: item.claim,
            properties: { assertion_id: item.assertion_id.value.to_i }, attrs: }
        end
        @context.trusted_writer.insert_edges(inserted) unless inserted.empty?

        ids = items.map { |item, *| item.assertion_id }.uniq.freeze
        allowed = @host.permissions.allowed_ids(**@scope, kind: :assertions, ids:)
        raise AccessDenied unless allowed.is_a?(Array) && allowed.size == ids.size && allowed.to_set == ids.to_set

        edges = @store.projection.endpoints_many(@context, ids.map { |id| id.value.to_i })
        canonical = Statements::GraphStorage.new(domain: @domain).find_canonical_many(
          @context, items.map { |item, *| item.claim }, vocabulary: @vocabulary
        )
        identities = {}
        items.each do |item, *|
          claim = canonical[item.claim]
          raise AccessDenied unless claim && edges[item.assertion_id.value.to_i] == [item.source, item.claim]

          verify_identity!(item, claim, identities:)
        end
        items.map { |item, storage, created, _| index_and_audit(item, storage, created, audit) }
      end

      def index_and_audit(assertion, storage, created, audit)
        changed = index(assertion, storage, newly_recorded: created)
        if created || changed
          action = created ? :assertion_recorded : :question_reindexed
          audit.call({ action:, assertion_id: assertion.assertion_id }.freeze)
        end
        assertion
      end

      def batch_store?
        @store.instance_of?(PostgresAssertions) && @store.projection.instance_of?(KeyedEdges)
      end

      def batchable?(records)
        @context.respond_to?(:insert_nodes) && @store.is_a?(PostgresAssertions) &&
          @store.projection.instance_of?(KeyedEdges) &&
          Statements::GraphStorage.method_defined?(:insert_scalar_batch) &&
          records.size <= Pglpg.configuration.max_rows && records.all? do |row|
            statement = row.fetch(:statement)
            statement.is_a?(Statements::Statement) && statement.qualifiers.empty? && !statement.value.is_a?(Ref) &&
              (row.keys & OPTIONAL_FIELDS).empty?
          end
      end

      def prepare_batch_row(source, statement:, fields:, mapping:, activity:, extractor:)
        raise ArgumentError, "expected source fields" unless fields.is_a?(Array) && fields.any?

        fields = fields.map { |field| token(field) }.freeze
        mapping, activity, extractor = [mapping, activity, extractor].map { |value| token(value) }
        validation = @session.validate(statement, stage: :ingestion)
        raise InvalidStatement, validation unless validation.valid?

        candidate = validation.statement
        allow_write!(source, candidate, mapping, fields, activity, extractor)
        [candidate, { mapping:, fields:, activity:, extractor:, event_at: nil, observed_through: nil }]
      end

      def insert_batch(source, revision, prepared, audit)
        actor = token(@host.actors.current_id(**@scope))
        attrs = @store.attributes(**@scope, source:)
        storage = Statements::GraphStorage.new(domain: @domain, node_attrs: attrs.fetch(:claim, {}),
                                               edge_attrs: attrs.fetch(:links, {}))
        begin
          refs = storage.insert_scalar_batch(@context, prepared.map(&:first), vocabulary: @vocabulary)
        rescue WriteRejected
          return nil
        end
        items = prepared.each_with_index.map do |(statement, values), i|
          row, created = @store.append(@partition.merge(values, source_revision: revision, source_id: source.ref.id,
                                                        claim_id: refs[i].id, actor_id: actor,
                                                        statement_json: Statements::Codec.dump(statement)))
          raise AccessDenied unless created && row.source_id == source.ref.id && row.claim_id == refs[i].id &&
                                    values.all? { |key, value| row.public_send(key) == value }

          item = materialize(row)
          verify_identity!(item, Statements::Record.new(refs[i], statement))
          visible!(item.assertion_id)
          item
        end
        @context.trusted_writer.insert_edges(items.map do |item|
          { type: :ASSERTS, from: item.source, to: item.claim, properties: { assertion_id: item.assertion_id.value.to_i },
            attrs: attrs.fetch(:assertion, {}) }
        end)
        edges = @store.projection.endpoints_many(@context, items.map { |item| item.assertion_id.value.to_i })
        bound = @vocabulary.for(@context, storage:)
        items.each do |item|
          raise AccessDenied unless edges[item.assertion_id.value.to_i] == [item.source, item.claim]

          index(item, bound, newly_recorded: true)
          audit.call({ action: :assertion_recorded, assertion_id: item.assertion_id }.freeze)
        end
        items
      end

      def index(assertion, storage, newly_recorded: false)
        @questions&.sync(assertion, **@scope, domain: @domain, newly_recorded:) do
          claim = resolve(assertion, storage)
          [claim, @session.keys(claim.statement).scope]
        end
      end

      def resolve(assertion, storage, claims: {})
        target = @store.current_claim(assertion, **@scope)
        return Statements::Record.new(target, assertion.statement) if target == assertion.claim
        raise AccessDenied unless target.is_a?(Ref) && target.node? && target.graph == @graph.name

        record = claims.fetch(target) { claims[target] = canonical!(storage, target) }
        record || raise(AccessDenied)
      end

      def preload(inputs, edges, claims, historical)
        refs = inputs.each_with_object([]) do |item, result|
          next unless edges[item.assertion_id.value.to_i] == [item.source, item.claim]

          result << item.claim
          result << historical.fetch(item.assertion_id) if historical.is_a?(Hash)
        end.uniq
        return if refs.size < 2

        storage = Statements::GraphStorage.new(domain: @domain)
        records = storage.find_canonical_many(@context, refs, vocabulary: @vocabulary)
        refs.each { |ref| claims[ref] = records[ref] }
      end

      def visible_pair(assertion, source, edges, claims, identities, historical)
        return unless source.respond_to?(:ref) && source.ref == assertion.source

        storage, = projection(source, read: true)
        if edges
          return unless edges[assertion.assertion_id.value.to_i] == [assertion.source, assertion.claim]

          original = claims.fetch(assertion.claim) { claims[assertion.claim] = canonical!(storage, assertion.claim) }
          raise AccessDenied unless original
          verify_identity!(assertion, original, identities:)
        else
          return unless @context.find(source.ref)

          original = verify!(assertion, storage)
        end
        return [assertion, resolve(assertion, storage, claims:)] unless historical
        return [assertion, original] if historical == :original

        target = historical.fetch(assertion.assertion_id)
        record = claims.fetch(target) { claims[target] = canonical!(storage, target) }
        [assertion, record] if record
      rescue AccessDenied, InvalidRef
        nil
      end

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

      def instant(value)
        return if value.nil?
        raise ArgumentError, "expected a Time" unless value.is_a?(Time)

        value.getutc.floor(6).freeze
      end

      def normalize_observation(stance:, confidence:, observed_at:, locators:, import_key:, metadata:)
        unless stance.nil? || %i[supports refutes].include?(stance)
          raise ArgumentError, "expected a supporting or refuting stance"
        end
        unless confidence.nil? || (confidence.is_a?(Numeric) && confidence.real? && confidence.finite? &&
                                  confidence.between?(0, 1))
          raise ArgumentError, "expected a confidence between zero and one"
        end
        unless locators.is_a?(Array) && locators.all? { |locator| locator.is_a?(String) }
          raise ArgumentError, "expected an array of locator strings"
        end
        raise ArgumentError, "expected a metadata object" unless metadata.is_a?(Hash)

        { stance:, confidence: confidence&.to_f, observed_at: instant(observed_at),
          locators: locators.map { |locator| token(locator) }.freeze,
          import_key: import_key.nil? ? nil : token(import_key), metadata: json_value(metadata) }.freeze
      end

      def json_value(value, depth: 0)
        raise ArgumentError, "observation metadata is too deeply nested" if depth > 32

        case value
        when Hash
          value.each_with_object({}) do |(key, item), object|
            unless key.is_a?(String) || key.is_a?(Symbol)
              raise ArgumentError, "expected string keys in observation metadata"
            end
            key = json_value(key.to_s, depth: depth + 1)
            raise ArgumentError, "duplicate observation metadata key" if object.key?(key)

            object[key] = json_value(item, depth: depth + 1)
          end.freeze
        when Array
          value.map { |item| json_value(item, depth: depth + 1) }.freeze
        when String
          string = value.encode(Encoding::UTF_8)
          raise ArgumentError, "expected UTF-8 observation metadata" unless string.valid_encoding? && !string.include?("\0")

          -string
        when Float
          raise ArgumentError, "expected finite observation metadata numbers" unless value.finite?

          value
        when Integer, TrueClass, FalseClass, NilClass
          value
        else
          raise ArgumentError, "expected JSON observation metadata"
        end
      rescue EncodingError
        raise ArgumentError, "expected UTF-8 observation metadata"
      end

      def stored_observation(row)
        normalize_observation(stance: row.stance&.to_sym, confidence: row.confidence, observed_at: row.observed_at,
                              locators: row.locators, import_key: row.import_key, metadata: row.metadata)
      end

      def allow_observation!(source, statement, observation)
        return if observation.values.compact.all? { |value| value.respond_to?(:empty?) && value.empty? }

        permission = @host.permissions
        unless permission.respond_to?(:record_observation?) &&
               permission.record_observation?(**@scope, source:, statement:, **observation) == true
          raise AccessDenied
        end
      end

      def allow_write!(source, statement, mapping, fields, activity, extractor, **times)
        permission = @host.permissions
        raise AccessDenied unless permission.respond_to?(:record?)

        granted = permission.record?(**@scope, source:, statement:, mapping:, fields:, activity:, extractor:, **times)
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

      def materialize(row, statements: {}, refs: {}, observation: nil)
        encoded = row.statement_json
        statement = statements.fetch(encoded) { statements[encoded] = Statements::Codec.load(encoded, vocabulary: @vocabulary) }
        source_id = row.source_id
        claim_id = row.claim_id
        source = refs.fetch(source_id) { refs[source_id] = @graph.ref(:node, source_id) }
        claim = refs.fetch(claim_id) { refs[claim_id] = @graph.ref(:node, claim_id) }
        Assertion.new(
          assertion_id: AssertionId.new(row.id), source_revision: -row.source_revision,
          source:, claim:, statement:,
          fields: row.fields.map { |field| -field }.freeze, mapping: -row.mapping, actor_id: -row.actor_id,
          activity: -row.activity, extractor: -row.extractor, created_at: row.created_at.dup.freeze,
          event_at: row.event_at&.dup&.freeze, observed_through: row.observed_through&.dup&.freeze,
          **(observation || stored_observation(row))
        )
      rescue Statements::ValidationError
        raise AccessDenied, "assertion unavailable", cause: nil
      end

      def projection(source, read: false)
        attrs = @store.attributes(**@scope, source:)
        if read && attrs.instance_of?(Hash) && attrs.empty?
          return @default_projection ||= begin
            storage = Statements::GraphStorage.new(domain: @domain)
            [@vocabulary.for(@context, storage:), {}.freeze].freeze
          end
        end

        storage = Statements::GraphStorage.new(domain: @domain, node_attrs: attrs.fetch(:claim, {}),
                                               edge_attrs: attrs.fetch(:links, {}))
        [@vocabulary.for(@context, storage:), attrs.fetch(:assertion, {})]
      end

      def canonical!(storage, ref)
        record = if @store.instance_of?(PostgresAssertions)
                   graph_storage = Statements::GraphStorage.new(domain: @domain)
                   graph_storage.find_canonical_many(@context, [ref], vocabulary: @vocabulary)[ref]
                 elsif @context.find(ref)&.label?(:CanonicalStatement)
                   storage.find(ref)
                 end
        record or raise AccessDenied
      end

      def verify!(assertion, storage, row: nil)
        if row && row_permissions?
          raise AccessDenied unless @partition.all? { |key, value| row.public_send(key) == value } && filter_rows([row]).one?
        else
          visible!(assertion.assertion_id)
        end
        endpoints = @store.projection.endpoints(@context, assertion.assertion_id)
        raise AccessDenied unless endpoints == [assertion.source, assertion.claim]

        record = canonical!(storage, assertion.claim)
        verify_identity!(assertion, record)
        record
      end

      def verify_identity!(assertion, record, identities: {})
        original = assertion.statement
        recorded = record.statement
        return if original.equal?(recorded) || (original.value.is_a?(Integer) && original.qualifiers.empty? && original.eql?(recorded))

        original_key = identities[original] ||= @vocabulary.identity_key(original, domain: @domain)
        recorded_key = identities[recorded] ||= @vocabulary.identity_key(recorded, domain: @domain)
        raise AccessDenied unless original_key == recorded_key
      end
    end
    private_constant :Assertions
  end
end
