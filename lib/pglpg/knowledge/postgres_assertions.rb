# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Only the projection knows how an assertion is represented in the graph.
    class KeyedEdges
      def insert(context, assertion, attrs:)
        context.trusted_writer.insert_edge(:ASSERTS, from: assertion.source, to: assertion.claim,
                                           properties: { assertion_id: assertion.assertion_id.value.to_i }, attrs:)
      end

      def endpoints(context, id)
        link = context.find_edge(:ASSERTS, assertion_id: id.value.to_i)
        [link.source, link.target] if link
      end

      # The keyed edge query also applies visibility to both endpoints.
      def endpoints_many(context, ids)
        result = {}
        ids.each_slice([500, Pglpg.configuration.max_rows].min) do |batch|
          links = context.match.node(:source).out(:ASSERTS, :claim, :CanonicalStatement, edge: :link)
                         .where(link: { assertion_id: batch }).return(:link).to_a
          links.each do |row|
            link = row.fetch(:link)
            result[link[:assertion_id]] = [link.source, link.target]
          end
        end
        result
      end
    end

    # One host-owned append-only table for each graph. The graph's assertion
    # key is the table's sequence, independent of a physical edge ID.
    class PostgresAssertions
      KEY = %i[identity_domain project_key source_revision mapping].freeze
      IMPORT_KEY = %i[identity_domain project_key import_key].freeze

      def self.create_table!(connection, table:, nodes_table:)
        name = table_name(table)

        connection.transaction(requires_new: true) do
          connection.create_table(name, id: :bigserial) do |t|
            t.text :identity_domain, :project_key, :source_revision, :mapping, null: false
            t.bigint :source_id, :claim_id, null: false
            t.text :actor_id, :activity, :extractor, :statement_json, null: false
            t.text :fields, array: true, null: false
            t.datetime :event_at, :observed_through
            t.datetime :created_at, null: false, default: -> { "statement_timestamp()" }
            t.index :claim_id
            t.index :source_id
            t.foreign_key nodes_table, column: :source_id
            t.foreign_key nodes_table, column: :claim_id
          end
          add_observation_columns!(connection, table: name)
          ImmutableTable.protect!(connection, name)
        end
      end

      # Add to an existing ledger before deploying writers and readers for
      # the new assertion shape. Existing IDs and timestamps are preserved.
      def self.add_observation_columns!(connection, table:)
        name = table_name(table)
        connection.transaction(requires_new: true) do
          connection.add_column(name, :stance, :text)
          connection.add_column(name, :confidence, :float)
          connection.add_column(name, :observed_at, :datetime, precision: 6)
          connection.add_column(name, :locators, :text, array: true, null: false, default: [])
          connection.add_column(name, :import_key, :text)
          connection.add_column(name, :metadata, :jsonb, null: false, default: {})
          connection.add_check_constraint(name, "stance IN ('supports', 'refutes')", name: "#{name}_stance")
          connection.add_check_constraint(name, "confidence BETWEEN 0 AND 1", name: "#{name}_confidence")
          connection.add_check_constraint(name, "jsonb_typeof(metadata) = 'object'", name: "#{name}_metadata")
          connection.remove_index(name, name: "#{name}_retry", if_exists: true)
          connection.add_index(name, KEY, unique: true, where: "import_key IS NULL", name: "#{name}_retry")
          connection.add_index(name, IMPORT_KEY, unique: true, where: "import_key IS NOT NULL", name: "#{name}_import")
        end
      end

      def self.table_name(table)
        name = table.to_s
        raise ArgumentError, "expected a short, unqualified table name" unless /\A[a-z][a-z0-9_]{0,39}\z/.match?(name)

        name
      end
      private_class_method :table_name

      attr_reader :projection

      def initialize(model:, redirects: nil, projection: KeyedEdges.new, host_savepoint: false, &attributes)
        @projection = projection
        @model = model
        @attributes = attributes
        @redirects = redirects
        @host_savepoint = host_savepoint
        freeze
      end

      def atomic(context:)
        connection = context.graph.connection
        unless @model.lease_connection.equal?(connection) && connection.transaction_open?
          raise AdapterError, "the host must open a transaction on the graph connection"
        end

        # The opt-in host already gives each assertion operation a savepoint
        # and lets write exceptions propagate through that boundary.
        result = @host_savepoint ? yield : connection.transaction(requires_new: true) { yield }
        result || raise(AdapterError, "assertion transaction rolled back")
      end

      def attributes(**scope)
        @attributes ? @attributes.call(**scope) : {}
      end

      def current_claim(assertion, **scope)
        @redirects ? @redirects.call(assertion:, **scope) : assertion.claim
      end

      def append(attributes)
        import = attributes[:import_key]
        index = import ? "#{@model.table_name}_import" : "#{@model.table_name}_retry"
        key = import ? attributes.slice(*IMPORT_KEY) : attributes.slice(*KEY).merge(import_key: nil)
        row, created = PostgresInsert.call(@model, attributes, unique_by: index, record_timestamps: false)
        # A concurrent writer can win the unique key. Read its committed row
        # in a fresh Read Committed snapshot without updating its provenance.
        unless row && key.all? { |column, value| row.public_send(column) == value }
          row = @model.uncached { @model.find_by(key) }
        end
        raise AccessDenied unless row

        [row, created]
      end

      def lookup_many(ids, context:, **scope)
        raise AdapterError, "expected the graph connection" unless @model.lease_connection.equal?(context.graph.connection)

        @model.where(id: ids.map(&:value), **scope).order(:id)
      end

      def lookup(id, **scope)
        return unless /\A[1-9][0-9]{0,18}\z/.match?(id.value) && id.value.to_i.bit_length <= 63

        @model.find_by(id: id.value.to_i, **scope)
      end

      def lock(id, context:, **scope)
        db = context.graph.connection
        unless @model.lease_connection.equal?(db) && db.transaction_open?
          raise AdapterError, "expected the graph transaction"
        end
        row = @model.where(id: id.value.to_i, **scope).lock("FOR NO KEY UPDATE").first
        raise AccessDenied unless row && row.id.to_s == id.value
      end
    end
  end
end
