# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Opt-in for contexts whose host has already set a transaction-local
    # timeout. Run ordinary compiled graph reads under one rollback boundary.
    # An explicit timeout, another viewer, or a retained context still uses
    # the core reader's independent savepoint and timeout restoration.
    module ScopedReads
      KEY = :pglpg_knowledge_read_context

      def with_scoped_reads
        previous = Thread.current[KEY]
        db = graph.connection
        raise AdapterError, "expected an open graph transaction" unless db.transaction_open?

        db.transaction(requires_new: true) do
          Thread.current[KEY] = self
          yield
        ensure
          Thread.current[KEY] = previous
        end
      rescue ActiveRecord::QueryCanceled
        raise QueryTimeout
      end

      def read(sql, **options)
        return super unless options.empty? && Thread.current[KEY].equal?(self)

        graph.connection.select_all(sql.to_s, "Pglpg", sql.binds).to_a
      end
    end
  end
end
