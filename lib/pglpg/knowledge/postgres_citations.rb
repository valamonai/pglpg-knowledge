# frozen_string_literal: true

module Pglpg
  module Knowledge
    class PostgresCitations
      include GraphPaths

      KEY = %i[question_id claim_id assertion_id reference_id actor_id draft].freeze
      STANCES = { supports: :SUPPORTS, contradicts: :CONTRADICTS }.freeze

      def self.declare_on(dsl)
        dsl.node :Citation do
          property :citation_id, :string, required: true
          key :citation_id
        end
        dsl.edge :USES, from: :Citation, to: :Reference
        STANCES.each_value { |type| dsl.edge type, from: :Citation, to: :CanonicalStatement }
      end

      def self.create_table!(connection, table:, questions:, assertions:, references:, nodes_table:)
        name = table.to_s
        raise ArgumentError, "expected a short, unqualified table name" unless /\A[a-z][a-z0-9_]{0,39}\z/.match?(name)

        connection.transaction(requires_new: true) do
          connection.create_table(name, id: :uuid) do |t|
            t.text :identity_domain, :project_key, :actor_id, :stance, null: false
            t.uuid :question_id, :reference_id, null: false
            t.bigint :claim_id, :assertion_id, null: false
            t.boolean :draft, null: false
            t.uuid :suggestion_id
            t.datetime :created_at, null: false, default: -> { "statement_timestamp()" }
            t.index KEY, unique: true, name: "#{name}_attribution"
            t.index :reference_id
            t.index :assertion_id
            t.index :claim_id
            t.index :suggestion_id
            t.check_constraint "stance IN ('supports', 'contradicts')"
            t.check_constraint "suggestion_id IS NULL OR (NOT draft AND suggestion_id <> id)"
            t.foreign_key questions, column: :question_id
            t.foreign_key assertions, column: :assertion_id
            t.foreign_key references, column: :reference_id
            t.foreign_key nodes_table, column: :claim_id
            t.foreign_key name, column: :suggestion_id
          end
          ImmutableTable.protect!(connection, name)
        end
      end

      def initialize(model:, suggestions: false, &attributes)
        raise ConfigurationError, "supply citation visibility attributes" unless attributes

        @model = model
        @suggestions = suggestions == true
        @attributes = attributes
        freeze
      end

      def suggestions? = @suggestions

      def transaction(context, write: false, &block)
        db = context.graph.connection
        raise AdapterError, "expected the graph connection" unless @model.lease_connection.equal?(db)
        if write
          raise AdapterError, "expected a host transaction" unless db.transaction_open?

          return db.transaction(requires_new: true, &block) || raise(AdapterError, "citation write rolled back")
        end

        db.transaction(**(db.transaction_open? ? {} : { isolation: :repeatable_read }), &block)
      end

      def append(attributes)
        inserted = @model.insert_all([attributes], unique_by: KEY, returning: %w[id], record_timestamps: false)
        row = @model.uncached { @model.find_by(attributes) }
        raise AccessDenied unless row

        [row, inserted.rows.any?]
      end

      def ids(**filters) = @model.where(**filters).ids

      def rows(ids:, **filters)
        keys = ids.map(&:value).grep(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/)
        @model.where(**filters, id: keys).order(:created_at, :id).to_a
      end

      def project(id, candidate:, reference:, assertion:, stance:, context:, project:)
        attrs = @attributes.call(context:, project:, candidate:, reference:, assertion:, stance:)
        writer = context.trusted_writer
        ref = writer.insert_node(:Citation, properties: { citation_id: id.value }, attrs: attrs.fetch(:node))
        writer.insert_edge(:USES, from: ref, to: reference.ref, attrs: attrs.fetch(:links))
        writer.insert_edge(STANCES.fetch(stance), from: ref, to: candidate.claim, attrs: attrs.fetch(:links))
      end

      # Missing, ambiguous, misdirected and opposite links all fail closed.
      def projections(context, rows)
        ids = rows.map(&:id)
        kinds = %i[USES SUPPORTS CONTRADICTS]
        uses, support, contradiction = if PrivatePaths.enabled?(context)
                                        PrivatePaths.targets(context, :Citation, :citation_id, ids, kinds)
                                      else
                                        kinds.map { |type| paths_by_key(context, :Citation, :citation_id, ids, type) }
                                      end
        rows.each_with_object({}) do |row, result|
          ref, reference = uses[row.id]
          next unless ref

          yes, no = row.stance == "supports" ? [support, contradiction] : [contradiction, support]
          target = context.graph.ref(:node, row.claim_id)
          next unless yes[row.id] == [ref, target] && !no.key?(row.id)

          result[row.id] = [ref, reference]
        end
      end

      def supplies(context, materials, sources:)
        return Set.new if materials.empty? || sources.empty?

        if PrivatePaths.enabled?(context)
          rows = PrivatePaths.read(context, :MaterialVersion, :version_id, materials.map(&:id).uniq,
                                   incoming: [:PROVIDES], endpoints: sources.map(&:id))
          return rows.to_set { |_, node, _, source, _| [context.graph.ref(:node, source), context.graph.ref(:node, node)] }
        end

        pairs = Set.new
        size = [500, Pglpg.configuration.max_rows].min
        materials.map(&:id).uniq.each_slice(size) do |ids|
          query = context.match.node_refs(:revision, sources.uniq)
                         .out(:PROVIDES, :version, :MaterialVersion, version_id: ids)
                         .return(:version, :revision).limit(size)
          offset = 0
          loop do
            page = query.offset(offset).to_a
            page.each { |row| pairs << [row.fetch(:revision).ref, row.fetch(:version).ref] }
            break if page.size < size

            offset += size
          end
        end
        pairs
      end
    end
  end
end
