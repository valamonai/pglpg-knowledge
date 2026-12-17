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
      def reviewed = where(state: :reviewed)
      def conflicting = where(conflicting: true)

      def for_property(name)
        raise ArgumentError, "expected a property symbol" unless name.is_a?(Symbol)

        where(property: name)
      end

      def for_project(key)
        unless [String, Symbol, Integer].any? { |type| key.is_a?(type) } && !key.to_s.strip.empty?
          raise ArgumentError, "expected a project key"
        end

        where(project: -key.to_s)
      end

      def search(text)
        unless text.is_a?(String) && text.valid_encoding? && !text.strip.empty? && !text.include?("\0")
          raise ArgumentError, "expected search text"
        end

        where(search: -text.strip.downcase)
      end

      def order(direction)
        raise ArgumentError, "expected :asc or :desc" unless %i[asc desc].include?(direction)

        where(order: direction)
      end

      def summary
        result = @fetch.call(:summary, criteria.freeze)
        unless result.is_a?(QueueSummary) && result.total.is_a?(Integer) && result.total >= 0 &&
               [result.pending, result.conflicting].all? { |n| n.is_a?(Integer) && n.between?(0, result.total) }
          raise AdapterError, "expected a queue summary"
        end

        result
      end
      def page(number) = where(page: positive(number))
      def per(number) = where(per: positive(number))

      def for_subject(ref)
        unless ref.is_a?(Ref) && ref.node? && ref.graph == @graph
          raise ArgumentError, "expected a node in this graph"
        end

        where(subject: ref)
      end

      def ids
        items = @fetch.call(:ids, page_filters)
        unless items.is_a?(Array) && items.size <= @filters.fetch(:per, 25) &&
               items.all?(QuestionId) && items.uniq.size == items.size
          raise AdapterError, "expected a page of distinct question IDs"
        end

        items
      end

      def to_a
        rows = @fetch.call(:list, page_filters)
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

      def page_filters = { page: 1, per: 25 }.merge(@filters).freeze
      def criteria = @filters.except(:page, :per, :order)
      def question?(item) = item.respond_to?(:id) && item.id.is_a?(QuestionId)
      def where(**filters) = self.class.new(@graph, @filters.merge(filters), &@fetch)

      def positive(number)
        raise ArgumentError, "expected a positive integer" unless number.is_a?(Integer) && number.positive?

        number
      end
    end
  end
end
