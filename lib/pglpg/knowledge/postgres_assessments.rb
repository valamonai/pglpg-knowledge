# frozen_string_literal: true

module Pglpg
  module Knowledge
    class PostgresAssessments
      STATUSES = %i[confirmed supported disputed rejected unverified request_evidence].freeze

      def self.create_table!(connection, table:, assertions:)
        name = table.to_s
        raise ArgumentError, "expected a short, unqualified table name" unless /\A[a-z][a-z0-9_]{0,39}\z/.match?(name)

        connection.transaction(requires_new: true) do
          connection.create_table(name, id: :bigserial) do |t|
            t.bigint :assertion_id, null: false
            t.text :identity_domain, :project_key, :status, :reason, :actor_id, null: false
            t.datetime :created_at, null: false, default: -> { "statement_timestamp()" }
            t.index %i[assertion_id id]
            t.check_constraint "status IN ('confirmed', 'supported', 'disputed', 'rejected', 'unverified', 'request_evidence')"
            t.check_constraint "length(btrim(reason)) > 0"
            t.foreign_key assertions, column: :assertion_id
          end
          ImmutableTable.protect!(connection, name)
        end
      end

      def initialize(model:)
        @model = model
        freeze
      end

      def transaction(context, write: false)
        db = connection(context)
        raise AdapterError, "expected a host transaction" if write && !db.transaction_open?

        options = db.transaction_open? ? { requires_new: write } : { isolation: :repeatable_read }
        db.transaction(**options) { yield }
      end

      def append(attributes)
        result = @model.insert_all!([attributes], returning: @model.column_names, record_timestamps: false)
        @model.instantiate(result.to_a.fetch(0))
      end

      def latest(ids, context:, **partition)
        connection(context)
        table = @model.quoted_table_name
        @model.where(**partition, assertion_id: ids.map(&:value))
              .select(Arel.sql("DISTINCT ON (#{table}.assertion_id) #{table}.*"))
              .order(:assertion_id, id: :desc)
      end

      # Evidence requests and clearing them change the review queue only.
      # Apply the predicate before DISTINCT ON so the last verdict stands.
      def verdicts(ids, **scope)
        latest(ids, **scope).where.not(status: %w[request_evidence unverified])
      end

      def history(id, context:, **partition)
        history_many([id], context:, **partition)
      end

      def history_many(ids, context:, **partition)
        connection(context)
        @model.where(**partition, assertion_id: ids.map(&:value)).order(:id)
      end

      private

      def connection(context)
        db = context.graph.connection
        raise AdapterError, "assessment model must use the graph connection" unless @model.lease_connection.equal?(db)

        db
      end
    end
  end
end
