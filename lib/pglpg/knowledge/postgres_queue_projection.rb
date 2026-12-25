# frozen_string_literal: true

require "base64"
require "digest/sha2"
require "json"

module Pglpg
  module Knowledge
    # Disposable checkpoints of authorized IDs, never evidence. Publish only
    # committed results. A hash collision evicts the other audience's checkpoint.
    class PostgresQueueProjection
      PACKED_PREFIX = "p1:"
      CLASSIFICATION_THRESHOLD = 1_000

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

      # Hold the same leased PostgreSQL session through check, build and
      # publish. Session locks span a read transaction and its later publish.
      # Use only on session-affine connections outside a caller transaction.
      def synchronize(db, audience:)
        raise AdapterError, "expected a leased session outside a transaction" if db.transaction_open?
        raise ArgumentError unless audience.is_a?(String) && !audience.empty?

        key = Digest::SHA256.digest([@table, audience].join("\0")).unpack1("q>")
        db.execute("SELECT pg_advisory_lock(#{key}::bigint)")
        begin
          yield
        ensure
          db.execute("SELECT pg_advisory_unlock(#{key}::bigint)")
        end
      end

      def fetch(db, audience:, revision:)
        return unless revision.is_a?(String) && !revision.empty?

        row = db.uncached do
          db.select_rows(<<~SQL).first
            SELECT ordered_ids, classifications FROM #{@table}
            WHERE slot = #{slot(audience)} AND audience = #{db.quote(audience)}
              AND revision = #{db.quote(revision)}
          SQL
        end
        return unless row

        snapshot = decode_snapshot(row.first, audience:, revision:)
        tabs = decode_classifications(row.last)
        [snapshot, tabs] if snapshot && tabs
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
            UPDATE #{@table} SET revision = #{db.quote(revision)}, classifications = #{db.quote(encode_classifications(classifications))}
            WHERE slot = #{slot(audience)} AND audience = #{db.quote(audience)} AND revision = #{db.quote(from)}
          SQL
        end

        db.execute(<<~SQL)
          INSERT INTO #{@table} (slot, audience, revision, ordered_ids, classifications)
          VALUES (#{slot(audience)}, #{db.quote(audience)}, #{db.quote(revision)},
                  #{db.quote(encode_snapshot(snapshot))}, #{db.quote(encode_classifications(classifications))})
          ON CONFLICT (slot) DO UPDATE SET audience = excluded.audience, revision = excluded.revision,
            ordered_ids = excluded.ordered_ids, classifications = excluded.classifications
        SQL
        true
      end

      private

      def encode_snapshot(snapshot)
        ids = snapshot.__send__(:ordered_ids)
        ids.is_a?(String) ? pack(ids) : JSON.generate(ids)
      end

      def decode_snapshot(text, audience:, revision:)
        if text.start_with?(PACKED_PREFIX)
          packed = unpack(text)
          return unless packed && (packed.bytesize % PackedUUIDs::WIDTH).zero?

          QueueSnapshot.__send__(:new, packed, audience, revision)
        else
          ids = JSON.parse(text)
          QueueSnapshot.from_ordered_ids(ids, audience:, revision:) if ids.is_a?(Array) && ids.all?(String)
        end
      end

      def encode_classifications(classifications)
        if classifications.size > CLASSIFICATION_THRESHOLD && (compact = QueueClassifications.pack(classifications))
          segments = compact.__send__(:segments)
          sizes = segments.map(&:bytesize).pack("N*")
          pack(sizes + segments.join)
        else
          JSON.generate(classifications.to_h)
        end
      end

      def decode_classifications(text)
        unless text.start_with?(PACKED_PREFIX)
          tabs = JSON.parse(text, freeze: true)
          return tabs.freeze if tabs.is_a?(Hash) && tabs.values.all?(String)

          return
        end

        payload = unpack(text)
        return unless payload && payload.bytesize >= 20

        sizes = payload.unpack("N5")
        keys, rows, offsets, sums, dictionary = sizes
        return unless payload.bytesize == 20 + sizes.sum && keys == rows * 4 &&
                      keys % PackedUUIDs::WIDTH == 0 && offsets == sums && offsets >= 4 && offsets % 4 == 0

        cursor = 20
        segments = sizes.map do |bytes|
          slice = payload.byteslice(cursor, bytes)
          cursor += bytes
          slice
        end
        return unless segments[2].unpack1("N", offset: offsets - 4) == dictionary &&
                      segments[3].unpack1("N", offset: sums - 4) == rows / 4

        QueueClassifications.__send__(:new, *segments)
      end

      # These are disposable checkpoints of code-validated, already authorized
      # rows. A checksum detects accidental corruption before the fast decoder
      # trusts offsets and order recorded by the encoder.
      def pack(payload)
        PACKED_PREFIX + Base64.strict_encode64(Digest::SHA256.digest(payload) + payload)
      end

      def unpack(text)
        bytes = Base64.strict_decode64(text.byteslice(PACKED_PREFIX.bytesize..))
        return if bytes.bytesize < 32

        payload = bytes.byteslice(32..)
        payload if bytes.byteslice(0, 32) == Digest::SHA256.digest(payload)
      end

      def slot(audience)
        Digest::SHA256.digest(audience).unpack1("N") % @slots
      end
    end
  end
end
