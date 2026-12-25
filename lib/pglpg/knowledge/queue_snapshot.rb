# frozen_string_literal: true

module Pglpg
  module Knowledge
    # A host can retain the order of a fully authorized enumeration if it
    # supplies a transactional version for every input to that enumeration.
    # Never retain evidence or decide current visibility from an ID alone.
    class QueueSnapshot
      def self.build(session, audience:, revision:, &eligible)
        raise ArgumentError unless eligible && revision.respond_to?(:call)

        token = revision.call
        raise AccessDenied unless token.is_a?(String) && !token.empty?

        ids = session.each_review_question.filter_map do |item|
          item.question.id.value if eligible.call(item)
        end
        raise StaleReview unless revision.call == token
        raise ArgumentError unless ids.each_cons(2).all? { |left, right| left > right }

        new(ids, audience, token)
      end

      # Only trusted adapters with a complete audience and revision boundary
      # can supply a pre-authorized enumeration.
      def self.from_ordered_ids(values, audience:, revision:)
        raise ArgumentError unless revision.is_a?(String) && !revision.empty?
        ids = values.map { |value| Identifier.normalize(value) }
        raise ArgumentError unless ids.each_cons(2).all? { |left, right| left > right }

        new(ids, audience, revision)
      end

      # Materialize strings and typed identifiers only when requested.
      def values = packed? ? Array.new(size) { |index| PackedUUIDs.unpack(@ids, index) } : @ids.dup
      def same_order?(other) = @ids == other.ordered_ids

      def include?(id)
        id = id.value if id.is_a?(QuestionId)
        index = position(@ids, id)
        index && value_at(index) == id ? true : false
      end

      protected def ordered_ids = @ids

      def initialize(ids, audience, token)
        raise ArgumentError unless audience.is_a?(String) && !audience.empty?

        @ids = compact(ids).freeze
        @audience = -audience
        @token = -token
        freeze
      end
      private_class_method :new

      def valid?(audience:, revision:)
        @audience == audience && @token == revision
      end

      # The host must account for every changed input since from. Authorize
      # all affected questions again, including IDs absent from this snapshot.
      def refresh(session, audience:, from:, revision:, affected:)
        raise AccessDenied unless valid?(audience:, revision: from)
        raise ArgumentError unless block_given? && affected.all? { |id| id.is_a?(QuestionId) }

        token = revision.call
        raise AccessDenied unless token.is_a?(String) && !token.empty?

        ids = @ids.dup
        affected.uniq.each_slice(100) do |batch|
          visible = session.review_questions(batch)
          batch.each do |id|
            include_id = visible.key?(id) && yield(visible.fetch(id))
            ids = edited(ids, id.value, include_id)
          end
        end
        raise StaleReview unless revision.call == token

        self.class.send(:new, ids, audience, token)
      end

      def size = packed? ? @ids.bytesize / PackedUUIDs::WIDTH : @ids.size

      def page(offset:, limit:)
        raise ArgumentError unless offset.is_a?(Integer) && offset >= 0 && limit.is_a?(Integer) && (1..500).cover?(limit)

        count = [limit, size - offset].min
        return [] unless count.positive?

        Array.new(count) { |index| QuestionId.new(value_at(offset + index)) }
      end

      def following(id)
        raise ArgumentError unless id.is_a?(QuestionId)

        index = position(@ids, id.value)
        value = index && value_at(index) == id.value ? value_at(index + 1) : value_at(0)
        QuestionId.new(value) if value
      end

      private

      def packed? = @ids.is_a?(String)

      def value_at(index)
        packed? ? PackedUUIDs.unpack(@ids, index) : @ids[index]
      end

      def position(ids, id)
        return unless id.is_a?(String)

        if ids.is_a?(String)
          key = PackedUUIDs.pack(id)
          PackedUUIDs.position(ids, key) if key
        else
          ids.bsearch_index { |item| item <= id }
        end
      end

      def compact(ids)
        return [] if ids.empty?
        return ids if ids.is_a?(String)

        packed = +"".b
        ids.each do |id|
          key = PackedUUIDs.pack(id)
          return ids unless key

          packed << key
        end
        packed
      end

      def edited(ids, id, include_id)
        if ids.is_a?(String)
          key = PackedUUIDs.pack(id)
          return edited(Array.new(ids.bytesize / PackedUUIDs::WIDTH) { |i| PackedUUIDs.unpack(ids, i) }, id, include_id) if !key && include_id
          return ids unless key

          width = PackedUUIDs::WIDTH
          index = PackedUUIDs.position(ids, key)
          offset = index ? index * width : ids.bytesize
          exists = ids.byteslice(offset, width) == key
          ids[offset, 0] = key if include_id && !exists
          ids[offset, width] = "" if !include_id && exists
        else
          index = position(ids, id)
          exists = index && ids[index] == id
          ids.insert(index || ids.size, id) if include_id && !exists
          ids.delete_at(index) if !include_id && exists
        end
        ids
      end
    end
  end
end
