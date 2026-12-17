# frozen_string_literal: true

module Pglpg
  module Knowledge
    QueueSummary = Data.define(:total, :pending, :conflicting) do
      def reviewed = total - pending
    end

    # A filter selects a whole question. It may never narrow its candidates.
    class QuestionSelection
      def initialize(filters, facets, **scope)
        @filters = filters
        @facets = facets
        @scope = scope
      end

      def attributes(item)
        data = @facets ? @facets.call(**@scope, question: item) : {}
        unless data.is_a?(Hash) && data.fetch(:text, "").is_a?(String) && data.fetch(:projects, []).is_a?(Array)
          raise AdapterError, "expected visible text and project keys"
        end

        { subject_id: item.subject.id, property_id: item.property.to_s,
          pending: item.pending?, conflicting: item.conflicting?,
          search_text: [item.id.value, item.property, data[:text]].compact.join(" ").downcase,
          project_keys: data.fetch(:projects, [@scope.fetch(:project)]).map(&:to_s).uniq }
      end

      def match?(item)
        return false if @filters[:state] && item.state != @filters[:state]
        return false if @filters[:conflicting] && !item.conflicting?
        return true unless @filters[:search] || @filters[:project]

        data = attributes(item)
        (!@filters[:search] || data[:search_text].include?(@filters[:search])) &&
          (!@filters[:project] || data[:project_keys].include?(@filters[:project]))
      end

      def restrict(entries)
        rows = entries.where.not(pending: nil)
        rows = rows.where(subject_id: @filters[:subject].id) if @filters[:subject]
        rows = rows.where(property_id: @filters[:property].to_s) if @filters[:property]
        rows = rows.where(pending: @filters[:state] == :pending) if @filters[:state]
        rows = rows.where(conflicting: true) if @filters[:conflicting]
        if @filters[:search]
          token = ActiveRecord::Base.sanitize_sql_like(@filters[:search])
          rows = rows.where("search_text LIKE ?", "%#{token}%")
        end
        rows = rows.where("? = ANY(project_keys)", @filters[:project]) if @filters[:project]
        rows
      end

      def order = @filters.fetch(:order, :asc)
      def offset = (@filters.fetch(:page) - 1) * per
      def per = @filters.fetch(:per)

      def summary(items)
        counts = items.each_with_object([0, 0, 0]) do |item, result|
          result[0] += 1
          result[1] += 1 if item.pending?
          result[2] += 1 if item.conflicting?
        end
        QueueSummary.new(*counts)
      end
    end
    private_constant :QuestionSelection
  end
end
