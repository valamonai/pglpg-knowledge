# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Compute exact days from a verified subset of the candidate ledger.
    # An unproved acceptance can override a confirmation. A proved
    # acceptance overrides all independent confirmations for the subject.
    class ExactDayIndex
      attr_reader :dates, :needs_verification, :proved_ids

      def initialize(rows:, proven:, clearance:)
        accepted = {}
        independent = Set.new
        uncertain = Set.new
        parsed_days = {}
        rows.each do |id, proof_id, level, literal|
          unless proof_id
            independent << id
            next
          end
          unless proven.include?(proof_id) && level.to_i.between?(1, clearance)
            uncertain << id
            next
          end

          day = parsed_days.fetch(literal) { parsed_days[literal] = parse(literal) }
          unless day
            uncertain << id
            next
          end
          previous = accepted[id]
          accepted[id] = previous.nil? || day == previous ? day : false
        end

        independent.subtract(accepted.keys)
        @needs_verification = (uncertain | independent).to_a.freeze
        @proved_ids = accepted.keys.to_set.subtract(uncertain).freeze
        @dates = accepted.select { |id, day| day && @proved_ids.include?(id) }.freeze
        @ordered = @dates.sort_by { |id, day| [ -day.jd, -id ] }.freeze
        @by_day = @ordered.group_by(&:last).transform_values { |values| values.map(&:first).freeze }.freeze
        freeze
      end

      def ordered
        @ordered
      end

      def range_ids(from, to)
        @by_day.flat_map do |day, ids|
          (!from || from <= day) && (!to || day <= to) ? ids : []
        end
      end

      private

      def parse(value)
        Date.iso8601(value).freeze unless value == PostgresFactCandidates::UNKNOWN_DAY
      rescue Date::Error
        nil
      end
    end
  end
end
