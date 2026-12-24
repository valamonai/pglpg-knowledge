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
          item.question.id if eligible.call(item)
        end
        raise StaleReview unless revision.call == token
        raise ArgumentError unless ids.each_cons(2).all? { |left, right| left.value > right.value }

        new(ids, audience, token)
      end

      # Only trusted adapters with a complete audience and revision boundary
      # can supply a pre-authorized enumeration.
      def self.from_ordered_ids(values, audience:, revision:)
        raise ArgumentError unless revision.is_a?(String) && !revision.empty?
        raise ArgumentError unless values.each_cons(2).all? { |left, right| left > right }

        new(values.map { |value| QuestionId.new(value) }, audience, revision)
      end

      def values = @ids.map(&:value)
      def same_order?(other) = @ids == other.ordered_ids

      protected def ordered_ids = @ids

      def initialize(ids, audience, token)
        raise ArgumentError unless audience.is_a?(String) && !audience.empty?

        @ids = ids.freeze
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
            index = ids.bsearch_index { |other| other.value <= id.value }
            exists = index && ids[index] == id
            include_id = visible.key?(id) && yield(visible.fetch(id))
            if include_id
              ids.insert(index || ids.size, id) unless exists
            elsif exists
              ids.delete_at(index)
            end
          end
        end
        raise StaleReview unless revision.call == token

        self.class.send(:new, ids, audience, token)
      end

      def size = @ids.size

      def page(offset:, limit:)
        raise ArgumentError unless offset.is_a?(Integer) && offset >= 0 && limit.is_a?(Integer) && (1..500).cover?(limit)

        @ids.slice(offset, limit) || []
      end

      def following(id)
        raise ArgumentError unless id.is_a?(QuestionId)

        index = @ids.bsearch_index { |item| item.value <= id.value }
        index && @ids[index] == id ? @ids[index + 1] : @ids.first
      end
    end
  end
end
