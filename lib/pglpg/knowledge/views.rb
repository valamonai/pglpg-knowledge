# frozen_string_literal: true

module Pglpg
  module Knowledge
    CandidateView = Data.define(:question_id, :claim, :statement, :assertions, :citations)
    ConflictView = Data.define(:question_id, :left, :right)
    AcceptedFact = Data.define(:question_id, :claim, :statement, :assertions, :citations, :resolution) do
      def subject = statement.subject
      def property = statement.property
      def value = statement.value
      def qualifiers = statement.qualifiers
      def entity? = value.is_a?(Ref)
    end
    ReviewView = Data.define(:question, :candidates, :conflicts, :latest, :effective, :accepted)
    ReviewLockInputs = Data.define(:current_ids, :assertions)
    QuestionObservations = Data.define(:question, :assertions)
    ReviewWithHistory = Data.define(:review, :view, :history, :assertions)
    DecisionView = Data.define(:decision, :effective, :candidates, :accepted)

    # A saved query retains its selector, never a permission grant or result.
    class Views
      def initialize(graph, subject:, property:, question_id:, &fetch)
        if !question_id.nil?
          unless question_id.is_a?(QuestionId) && subject.nil? && property.nil?
            raise ArgumentError, "expected just a QuestionId"
          end
        elsif !subject.is_a?(Ref) || !subject.node? || subject.graph != graph || !property.is_a?(Symbol)
          raise ArgumentError, "expected a subject node and property"
        end
        @selector = { subject:, property:, question_id: }.freeze
        @fetch = fetch
        freeze
      end

      def reviews = @fetch.call(@selector, :reviews, nil)
      def candidates = reviews.flat_map(&:candidates).freeze
      def conflicts = reviews.flat_map(&:conflicts).freeze

      def accepted(as_of: nil)
        snapshots = as_of.nil? ? reviews : @fetch.call(@selector, :at, cutoff(as_of))
        snapshots.flat_map(&:accepted).freeze
      end

      def history(as_of: nil) = @fetch.call(@selector, :history, as_of.nil? ? nil : cutoff(as_of))

      private

      def cutoff(time)
        raise ArgumentError, "expected a decision time" unless time.is_a?(Time)

        time.getutc.floor(6).freeze
      end
    end
  end
end
