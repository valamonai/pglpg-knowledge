# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Host queries apply visibility before computing status, order or limits.
    class Questions
      def initialize(graph, filters = {}, &fetch)
        @graph = graph
        @filters = filters.freeze
        @fetch = fetch
        freeze
      end

      def pending = where(state: :pending)
      def page(number) = where(page: positive(number))
      def per(number) = where(per: positive(number))

      def for_subject(ref)
        unless ref.is_a?(Ref) && ref.node? && ref.graph == @graph
          raise ArgumentError, "expected a node in this graph"
        end

        where(subject: ref)
      end

      def to_a
        rows = @fetch.call(:list, { page: 1, per: 25 }.merge(@filters).freeze)
        unless rows.is_a?(Array) && rows.size <= @filters.fetch(:per, 25) &&
               rows.all? { |row| question?(row) } && rows.map(&:id).uniq.size == rows.size
          raise AdapterError, "expected one page of distinct questions"
        end
        rows
      end

      def count
        total = @fetch.call(:count, criteria.freeze)
        raise AdapterError, "expected a nonnegative count" unless total.is_a?(Integer) && total >= 0

        total
      end

      def find(id)
        raise ArgumentError, "expected a QuestionId" unless id.is_a?(QuestionId)

        row = @fetch.call(:find, criteria.merge(id:).freeze)
        return if row.nil?
        raise AdapterError, "unexpected question" unless question?(row) && row.id == id

        row
      end

      private

      def criteria = @filters.except(:page, :per)
      def question?(item) = item.respond_to?(:id) && item.id.is_a?(QuestionId)
      def where(**filters) = self.class.new(@graph, @filters.merge(filters), &@fetch)

      def positive(number)
        raise ArgumentError, "expected a positive integer" unless number.is_a?(Integer) && number.positive?

        number
      end
    end
  end
end
