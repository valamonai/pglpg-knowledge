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
          links = context.match.node(:source).out(:ASSERTS, :claim, edge: :link)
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

      def self.create_table!(connection, table:, nodes_table:)
        name = table.to_s
        raise ArgumentError, "expected a short, unqualified table name" unless /\A[a-z][a-z0-9_]{0,39}\z/.match?(name)

        connection.transaction(requires_new: true) do
          connection.create_table(name, id: :bigserial) do |t|
            t.text :identity_domain, :project_key, :source_revision, :mapping, null: false
            t.bigint :source_id, :claim_id, null: false
            t.text :actor_id, :activity, :extractor, :statement_json, null: false
            t.text :fields, array: true, null: false
            t.datetime :created_at, null: false, default: -> { "CURRENT_TIMESTAMP" }
            t.index KEY, unique: true, name: "#{name}_retry"
            t.index :claim_id
            t.index :source_id
            t.foreign_key nodes_table, column: :source_id
            t.foreign_key nodes_table, column: :claim_id
          end
          function = connection.quote_table_name("#{name}_immutable")
          connection.execute(<<~SQL)
            CREATE FUNCTION #{function}() RETURNS trigger LANGUAGE plpgsql AS $body$
            BEGIN
              RAISE EXCEPTION 'assertions are immutable';
            END
            $body$
          SQL
          connection.execute(<<~SQL)
            CREATE TRIGGER preserve_assertions BEFORE UPDATE OR DELETE ON #{connection.quote_table_name(name)}
              FOR EACH ROW EXECUTE FUNCTION #{function}()
          SQL
        end
      end

      attr_reader :projection

      def initialize(model:, redirects: nil, projection: KeyedEdges.new, &attributes)
        @projection = projection
        @model = model
        @attributes = attributes
        @redirects = redirects
        freeze
      end

      def atomic(context:)
        connection = context.graph.connection
        unless @model.lease_connection.equal?(connection) && connection.transaction_open?
          raise AdapterError, "the host must open a transaction on the graph connection"
        end

        connection.transaction(requires_new: true) { yield } || raise(AdapterError, "assertion transaction rolled back")
      end

      def attributes(**scope)
        @attributes ? @attributes.call(**scope) : {}
      end

      def current_claim(assertion, **scope)
        @redirects ? @redirects.call(assertion:, **scope) : assertion.claim
      end

      def append(attributes)
        inserted = @model.insert_all([attributes], unique_by: KEY, returning: %w[id], record_timestamps: false)
        # A concurrent writer can win the unique key. Read its committed row
        # in a fresh Read Committed snapshot without updating its provenance.
        row = @model.uncached { @model.find_by(attributes.slice(*KEY)) }
        raise AccessDenied unless row
        [row, inserted.rows.any?]
      end

      def lookup_many(ids, context:, **scope)
        raise AdapterError, "expected the graph connection" unless @model.lease_connection.equal?(context.graph.connection)

        @model.where(id: ids.map(&:value), **scope).order(:id)
      end

      def lookup(id, **scope)
        return unless /\A[1-9][0-9]{0,18}\z/.match?(id.value) && id.value.to_i.bit_length <= 63

        @model.find_by(id: id.value.to_i, **scope)
      end
    end
  end
end
