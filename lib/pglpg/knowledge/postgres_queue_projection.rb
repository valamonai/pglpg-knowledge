# frozen_string_literal: true

require "digest/sha2"
require "json"

module Pglpg
  module Knowledge
    # Disposable checkpoints of authorized IDs, never evidence. Publish only
    # committed results. A hash collision evicts the other audience's checkpoint.
    class PostgresQueueProjection
      def initialize(table:, slots: 64)
        raise ArgumentError unless /\A[a-z][a-z0-9_]{0,50}\z/.match?(table.to_s)
        raise ArgumentError unless slots.is_a?(Integer) && slots.between?(1, 65_536)

        @table = %(public."#{table}")
        @slots = slots
      end

      def install(db)
        db.execute(<<~SQL)
          CREATE TABLE #{@table} (
            slot integer PRIMARY KEY, audience text NOT NULL, revision text NOT NULL,
            ordered_ids text NOT NULL, classifications text NOT NULL
          )
        SQL
      end

      def fetch(db, audience:, revision:)
        row = db.uncached do
          db.select_rows(<<~SQL).first
            SELECT ordered_ids, classifications FROM #{@table}
            WHERE slot = #{slot(audience)} AND audience = #{db.quote(audience)}
              AND revision = #{db.quote(revision)}
          SQL
        end
        return unless row

        ids = JSON.parse(row.first)
        tabs = JSON.parse(row.last, freeze: true)
        return unless ids.is_a?(Array) && ids.all?(String) && tabs.is_a?(Hash) && tabs.values.all?(String)

        [QueueSnapshot.from_ordered_ids(ids, audience:, revision:), tabs.freeze]
      rescue JSON::ParserError, ArgumentError
        nil
      end

      def publish(db, snapshot, audience:, revision:, classifications: {}, previous: nil, from: nil)
        raise AdapterError, "publish after commit" if db.transaction_open?
        raise StaleReview unless snapshot.valid?(audience:, revision:)

        if previous && previous.valid?(audience:, revision: from) && snapshot.same_order?(previous)
          # The common case is new support for an existing question. Do
          # not transport or rewrite the ordered ID array for these updates.
          return db.update(<<~SQL).positive?
            UPDATE #{@table} SET revision = #{db.quote(revision)}, classifications = #{db.quote(JSON.generate(classifications))}
            WHERE slot = #{slot(audience)} AND audience = #{db.quote(audience)} AND revision = #{db.quote(from)}
          SQL
        end

        db.execute(<<~SQL)
          INSERT INTO #{@table} (slot, audience, revision, ordered_ids, classifications)
          VALUES (#{slot(audience)}, #{db.quote(audience)}, #{db.quote(revision)},
                  #{db.quote(JSON.generate(snapshot.values))}, #{db.quote(JSON.generate(classifications))})
          ON CONFLICT (slot) DO UPDATE SET audience = excluded.audience, revision = excluded.revision,
            ordered_ids = excluded.ordered_ids, classifications = excluded.classifications
        SQL
        true
      end

      private

      def slot(audience)
        Digest::SHA256.digest(audience).unpack1("N") % @slots
      end
    end
  end
end
