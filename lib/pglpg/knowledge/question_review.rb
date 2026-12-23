# frozen_string_literal: true

module Pglpg
  module Knowledge
    Provenance = Data.define(:report_id, :source_ids, :evidence_ids)
    ResolutionSnapshot = Data.define(:considered, :accepted)
    QuestionCounts = Data.define(:reports, :sources, :evidence)
    Candidate = Data.define(:claim, :statement, :assertion_ids, :counts, :refutation_ids) do
      def observation_ids = (assertion_ids + refutation_ids).freeze
    end
    Question = Data.define(:id, :subject, :property, :candidates, :counts, :conflicts, :effective_acceptance, :state) do
      def pending? = state == :pending
      def conflicting? = !conflicts.empty?
    end

    # Compute every public field from the authorized subset. A question row
    # carries no global state, totals or representative claim.
    class QuestionReview
      def initialize(registry, domain, provenance, resolution, **scope)
        @registry = registry
        @domain = domain
        @provenance = provenance
        @resolution = resolution
        @scope = scope
      end

      def build(rows, groups)
        assertions = groups.values.flat_map { |pairs| pairs.map(&:first) }
        return [] if assertions.empty?

        inputs = @provenance.call(assertions: assertions.freeze, **@scope)
        raise AdapterError, "expected provenance by AssertionId" unless inputs.is_a?(Hash)

        rows.filter_map do |row|
          matches = {}
          pairs = groups[row.id].select do |assertion, claim|
            inputs.key?(assertion.assertion_id) && matches.fetch(claim) { matches[claim] = matches?(row, claim) }
          end
          next if pairs.empty?

          candidates = pairs.group_by { |_, claim| claim.ref }.filter_map do |ref, group|
            objections, support = group.partition { |assertion, _| assertion.stance == :refutes }
            next if support.empty?

            ids = support.map { |assertion, _| assertion.assertion_id }.freeze
            opposing = objections.map { |assertion, _| assertion.assertion_id }.freeze
            Candidate.new(ref, group.first.last.statement, ids, counts(inputs, ids), opposing)
          end.freeze
          next if candidates.empty?

          question(row, candidates, counts(inputs, candidates.flat_map(&:assertion_ids)))
        end
      end

      private

      def matches?(row, claim)
        statement = claim.statement
        key = @registry.vocabulary.scope_key(statement, domain: @domain)
        key && row.subject_id == statement.subject.id && row.property_id == statement.property.to_s &&
          row.scope_version == key.version && row.scope_digest == key.digest && row.scope_canonical == key.canonical
      end

      def counts(inputs, ids)
        items = inputs.values_at(*ids)
        unless items.all? { |p| p.is_a?(Provenance) && p.source_ids.is_a?(Array) && p.evidence_ids.is_a?(Array) }
          raise AdapterError, "expected visible provenance"
        end

        QuestionCounts.new(items.filter_map(&:report_id).uniq.size, items.flat_map(&:source_ids).uniq.size,
                           items.flat_map(&:evidence_ids).uniq.size)
      end

      def question(row, candidates, totals)
        conflicts = candidates.combination(2).filter_map do |left, right|
          [left.claim, right.claim].freeze if @registry.compare(left.statement, right.statement) == :conflicting
        end.freeze
        id = QuestionId.new(row.id)
        decision = snapshot(row, id, candidates.map(&:claim))
        statement = candidates.first.statement
        question = Question.new(id, statement.subject, statement.property, candidates, totals, conflicts, [].freeze, :pending)
        self.class.apply(question, decision)
      end

      def self.apply(question, decision)
        return question unless decision

        accepted = decision.accepted.uniq.freeze
        pending = question.conflicts.any? do |pair|
          (pair - decision.considered).any? && (accepted.empty? || pair.intersect?(accepted))
        end
        question.with(effective_acceptance: accepted, state: pending ? :pending : :reviewed)
      end

      def snapshot(row, id, visible)
        return unless @resolution && row.latest_resolution_id

        result = @resolution.call(**@scope, question_id: id, latest_resolution_id: row.latest_resolution_id,
                                  effective_acceptance_id: row.effective_acceptance_id)
        return if result.nil?
        unless result.is_a?(ResolutionSnapshot) && result.considered.is_a?(Array) && result.accepted.is_a?(Array)
          raise AdapterError, "expected a resolution snapshot"
        end
        return unless result.considered.intersect?(visible) && (result.accepted - visible).empty?
        return unless (result.accepted - result.considered).empty?
        return unless row.effective_acceptance_id.nil? == result.accepted.empty?

        result
      end
    end
    private_constant :QuestionReview
  end
end
