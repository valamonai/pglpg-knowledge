# frozen_string_literal: true

require "openssl"
require "securerandom"

module Pglpg
  module Knowledge
    class PostgresResolutions
      include ResolutionGraph

      def self.declare_on(dsl, agent: :Agent)
        ResolutionGraph.declare_on(dsl, agent:)
      end

      def self.create_tables!(connection, resolutions:, considered:, selections:, questions:, assertions:, citations:, nodes_table:)
        names = [resolutions, considered, selections].map(&:to_s)
        unless names.uniq.size == 3 && names.all? { |n| /\A[a-z][a-z0-9_]{0,39}\z/.match?(n) }
          raise ArgumentError, "expected three short, unqualified table names"
        end

        connection.transaction(requires_new: true) do
          connection.create_table(resolutions, id: :uuid) do |t|
            t.uuid :question_id, null: false
            t.bigint :position, :actor_node_id, null: false
            t.text :project_key, :actor_id, :action, null: false
            t.text :reason
            t.datetime :created_at, null: false, default: -> { "statement_timestamp()" }
            t.index %i[question_id position], unique: true
            t.foreign_key questions, column: :question_id
            t.foreign_key nodes_table, column: :actor_node_id
            t.check_constraint "action IN ('accept', 'replace', 'reaffirm', 'request_evidence', 'dispute', 'revoke')"
            t.check_constraint "action NOT IN ('replace', 'request_evidence') OR NULLIF(btrim(reason), '') IS NOT NULL"
          end
          connection.create_table(considered, id: false) do |t|
            t.uuid :resolution_id, null: false
            t.bigint :assertion_id, :claim_id, null: false
            t.boolean :accepted, null: false
            t.index %i[resolution_id assertion_id], unique: true
            t.index :assertion_id
            t.foreign_key resolutions, column: :resolution_id, deferrable: :deferred
            t.foreign_key assertions, column: :assertion_id
            t.foreign_key nodes_table, column: :claim_id
          end
          connection.create_table(selections, id: false) do |t|
            t.uuid :resolution_id, :citation_id, null: false
            t.integer :position, null: false
            t.text :excerpt
            t.index %i[resolution_id citation_id], unique: true
            t.index %i[resolution_id position], unique: true
            t.index :citation_id
            t.foreign_key resolutions, column: :resolution_id, deferrable: :deferred
            t.foreign_key citations, column: :citation_id
          end
          names.each { |name| ImmutableTable.protect!(connection, name) }
          seal_inputs!(connection, *names)
        end
      end

      # Legacy decisions retain the citation-ID order previously used to read them.
      def self.add_ordered_evidence!(connection, selections:)
        connection.transaction(requires_new: true) do
          connection.add_column(selections, :position, :integer)
          connection.add_column(selections, :excerpt, :text)
          connection.add_index(selections, %i[resolution_id position], unique: true)
        end
      end

      # The deferred foreign keys allow a new event's inputs to be inserted
      # first. Once the event exists, even new associations are forbidden.
      def self.seal_inputs!(connection, resolutions, *tables)
        function = connection.quote_table_name("#{resolutions}_sealed")
        connection.execute(<<~SQL)
          CREATE FUNCTION #{function}() RETURNS trigger LANGUAGE plpgsql AS $body$
          BEGIN
            IF EXISTS (SELECT 1 FROM #{connection.quote_table_name(resolutions)} WHERE id = NEW.resolution_id) THEN
              RAISE EXCEPTION 'resolution inputs are sealed';
            END IF;
            RETURN NEW;
          END
          $body$
        SQL
        tables.each do |table|
          connection.execute(<<~SQL)
            CREATE TRIGGER sealed_inputs BEFORE INSERT ON #{connection.quote_table_name(table)}
              FOR EACH ROW EXECUTE FUNCTION #{function}()
          SQL
        end
      end
      private_class_method :seal_inputs!

      def initialize(resolutions:, considered:, selections:, secret:, revision:, dispute_reason: false, &attributes)
        unless secret.is_a?(String) && secret.bytesize >= 32 && revision.respond_to?(:call) && attributes
          raise ConfigurationError, "supply a signing key, policy revision callback and graph visibility block"
        end

        @rows = resolutions
        @considered = considered
        @selections = selections
        @secret = -secret
        @revision = revision
        @dispute_reason = dispute_reason
        @attributes = attributes
        freeze
      end

      def inspect = "#<PostgresResolutions>"
      def dispute_reason? = @dispute_reason

      def transaction(context, write: false, &block)
        db = context.graph.connection
        unless [@rows, @considered, @selections].all? { |model| model.lease_connection.equal?(db) }
          raise AdapterError, "resolution models must use the graph connection"
        end
        if write
          raise AdapterError, "expected a host transaction" unless db.transaction_open?

          return db.transaction(requires_new: true, &block) || raise(AdapterError, "decision rolled back")
        end

        db.transaction(**(db.transaction_open? ? {} : { isolation: :repeatable_read }), &block)
      end

      def token(parts, **scope)
        revision = @revision.call(**scope)
        unless revision.is_a?(Integer) || (revision.is_a?(String) && !revision.strip.empty?)
          raise AdapterError, "expected a review policy revision"
        end

        OpenSSL::HMAC.hexdigest("SHA256", @secret, JSON.generate([1, revision, @dispute_reason, parts])).freeze
      end

      def append(question:, claims:, evidence:, **attrs)
        position = @rows.where(question_id: question.id.value).maximum(:position).to_i + 1
        id = SecureRandom.uuid
        insert_considered(id, question.candidates, claims)
        @selections.insert_all!(evidence.map.with_index do |item, position|
          { resolution_id: id, citation_id: item.citation_id.value, position:, excerpt: item.excerpt }
        end)
        # Let PostgreSQL stamp the decision using the same clock as assertions.
        @rows.insert_all!([{ **attrs, id:, question_id: question.id.value, position: }], record_timestamps: false)
        id
      end

      # Determine both pointers in event order before applying any viewer
      # filter. The position also breaks ties at a common decision timestamp.
      # The columns are fixed by create_tables!. Expand each candidate's
      # ordered IDs in PostgreSQL, without allocating one Rails insert per
      # observation. Keep the entire considered set in a single statement.
      def insert_considered(id, candidates, claims)
        db = @considered.lease_connection
        ids, nodes, flags = [], [], []
        candidates.each do |candidate|
          selected = claims.include?(candidate.claim)
          node = Integer(candidate.claim.id)
          candidate.assertion_ids.each do |key|
            ids << Integer(key.value, 10)
            nodes << node
            flags << selected
          end
          candidate.refutation_ids.each do |key|
            ids << Integer(key.value, 10)
            nodes << node
            flags << false
          end
        end
        return if ids.empty?

        db.execute(<<~SQL)
          INSERT INTO #{db.quote_table_name(@considered.table_name)} (resolution_id, assertion_id, claim_id, accepted)
          SELECT #{db.quote(id)}::uuid, input.*
          FROM unnest(ARRAY[#{ids.join(",")}]::bigint[], ARRAY[#{nodes.join(",")}]::bigint[],
                      ARRAY[#{flags.join(",")}]::boolean[]) AS input
        SQL
      end
      private :insert_considered

      def covered_history?(id, keys)
        # Restrict to the question before reading considered rows. An
        # anti-filter over all observations can otherwise scan unrelated
        # decisions before PostgreSQL applies the question predicate.
        events = @rows.where(question_id: id).pluck(:id)
        return true if events.empty?

        current = keys.to_set { |key| Integer(key.value, 10) }
        events.each_slice(100).all? do |batch|
          @considered.where(resolution_id: batch).pluck(:assertion_id).all? { |key| current.include?(key) }
        end
      end

      def history_exists(question_id)
        @rows.where(@rows.arel_table[:question_id].eq(question_id)).arel.exists
      end

      def timeline(question_ids, through:)
        rows = @rows.where(question_id: question_ids)
        rows = rows.where(created_at: ..through) if through
        rows.order(:question_id, :position).pluck(:question_id, :id, :action).group_by(&:first)
      end

      def ids(question_id)
        @rows.where(question_id: question_id.value).order(:position).ids
      end

      def using_citations(project, citation_ids)
        selected = @selections.where(citation_id: citation_ids.map(&:value)).select(:resolution_id)
        @rows.where(project_key: project.to_s, id: selected).order(:question_id, :position)
             .pluck(:question_id, :id).group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
      end

      Event = Data.define(:row, :inputs, :evidence, :links) do
        def ids = evidence.map(&:citation_id).freeze

        def projection(claims, citations)
          ref, accepted, selected = links
          return unless exact?(ref, accepted, claims) && exact?(ref, selected, citations.map(&:ref))

          ref
        end

        private

        def exact?(ref, paths, expected)
          paths.size == expected.size && (expected.map { |target| [ref, target] } - paths).empty?
        end
      end
      private_constant :Event

      def events(context, question_id, project, granted)
        events_for(context, [question_id.value], project, granted)
      end

      def events_for(context, question_ids, project, granted)
        rows = @rows.where(id: granted.map(&:value), question_id: question_ids, project_key: project.to_s).to_a
        paths = projections(context, rows)
        return {} if paths.empty?

        inputs = @considered.where(resolution_id: paths.keys).order(:assertion_id)
                            .pluck(:resolution_id, :assertion_id, :claim_id, :accepted).group_by(&:first)
        selections = @selections.where(resolution_id: paths.keys).order(:position, :citation_id)
                                .pluck(:resolution_id, :citation_id, :excerpt).group_by(&:first)
        rows.each_with_object({}) do |row, result|
          next unless paths.key?(row.id)

          evidence = selections.fetch(row.id, []).map do |_, key, excerpt|
            EvidenceSelection.new(citation_id: CitationId.new(key), excerpt:)
          end.freeze
          result[row.id] = Event.new(row, inputs.fetch(row.id, []).map { |item| item.drop(1) }, evidence, paths.fetch(row.id))
        end
      end

      # Replay the entire question, never a viewer-filtered subset.
      def replay(question_id)
        latest = effective = nil
        @rows.where(question_id: question_id.value).order(:position).pluck(:id, :action).each do |id, action|
          latest = id
          effective = next_acceptance(effective, action.to_sym, id)
        end
        [latest, effective]
      end

      def next_acceptance(previous, action, id)
        case action
        when :accept, :replace, :reaffirm then id
        when :revoke then nil
        when :request_evidence, :dispute then previous
        else raise AdapterError, "invalid resolution action"
        end
      end
    end
  end
end
