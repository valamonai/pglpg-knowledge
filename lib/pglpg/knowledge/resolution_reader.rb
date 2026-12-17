# frozen_string_literal: true

module Pglpg
  module Knowledge
    Resolution = Data.define(:id, :ref, :question_id, :action, :claims, :considered, :citation_ids,
                             :actor_id, :reason, :created_at) do
      def assertion_ids = considered.keys.freeze
      def inspect = "#<Resolution #{action}>"
      alias to_s inspect
    end

    Review = Data.define(:question, :citations, :latest, :effective, :token) do
      def inspect = "#<Review>"
      alias to_s inspect
    end

    # Read exact pointers under current permissions. Losing the effective
    # decision must never reactivate an older, more visible acceptance.
    class ResolutionReader
      def initialize(session, host, domain, scope, assertions, citations, registry, &question)
        @session = session
        @host = host
        @scope = scope
        @domain = domain
        @context = scope.fetch(:context)
        @project = scope.fetch(:project)
        @store = host.resolutions
        @assertions = assertions
        @citations = citations
        @registry = registry
        @question = question
      end

      def decorate(questions, rows)
        @store.transaction(@context) do
          index = rows.index_by(&:id)
          questions.map do |question|
            apply(question, *pointers(question, index.fetch(question.id.value)))
          end
        end
      end

      def history(id)
        @store.transaction(@context) do
          next [] unless @question.call(id)

          visible(id, @store.ids(id)).values
        end
      end

      def review(id)
        @store.transaction(@context) do
          row = @host.questions.review_row(id, context: @context, domain: @domain)
          snapshot(row) if row
        end
      end

      private

      def snapshot(row)
        id = QuestionId.new(row.id)
        question = @question.call(id)
        return unless question

        latest, effective = pointers(question, row)
        question = apply(question, latest, effective)
        citations = @citations.for_question(question)
        question = @citations.with_counts([question], items: citations).first
        token = signature(row, question, citations, latest, effective)
        Review.new(question, citations, latest, effective, token)
      end

      def actor_id
        id = @host.actors.current_id(**@scope)
        raise AccessDenied unless id.is_a?(String) || id.is_a?(Symbol) || id.is_a?(Integer)
        raise AccessDenied if id.to_s.strip.empty? || id.to_s.include?("\0")

        -id.to_s
      end

      def signature(row, question, citations, latest, effective)
        candidates = question.candidates.map do |candidate|
          [candidate.claim.id, @session.keys(candidate.statement).statement.digest, candidate.assertion_ids.map(&:value)]
        end
        sources = citations.map do |citation|
          [citation.id.value, citation.claim.id, citation.reference.id.value, citation.reference.material.fingerprint]
        end
        version = question.candidates.first.statement.definition_version
        rule = @registry.rule(question.property, version:)
        policy = [rule.cardinality, rule.conflicts, rule.constraints.map(&:to_h)]
        parts = [@context.graph.name, @domain, @project.to_s, actor_id, row.id, row.lock_version, policy,
                 row.latest_resolution_id, row.effective_acceptance_id, latest&.id&.value, effective&.id&.value,
                 candidates, sources]
        @store.token(parts, **@scope, question:)
      end

      def pointers(question, row)
        ids = [row.latest_resolution_id, row.effective_acceptance_id].compact.uniq
        return [nil, nil] if ids.empty?

        records = visible(question.id, ids)
        latest = records[row.latest_resolution_id]
        effective = records[row.effective_acceptance_id]
        return [nil, nil] unless latest && (!row.effective_acceptance_id || effective)
        expected = @store.next_acceptance(row.effective_acceptance_id, latest.action, latest.id.value)
        return [nil, nil] unless expected == row.effective_acceptance_id
        if effective
          return [nil, nil] if effective.claims.empty? || !(effective.claims - question.candidates.map(&:claim)).empty?
        end

        [latest, effective]
      end

      def apply(question, latest, effective)
        return question if !latest || latest.action == :revoke

        decision = ResolutionSnapshot.new(latest.considered.values.uniq, effective ? effective.claims : [])
        QuestionReview.apply(question, decision)
      end

      def visible(question_id, ids)
        requested = ids.map { |id| ResolutionId.new(id) }.freeze
        return {} if requested.empty?

        grants = @host.permissions.allowed_ids(**@scope, kind: :resolutions, ids: requested)
        raise AccessDenied unless grants.is_a?(Array) && (grants - requested).empty?

        (requested & grants).each_with_object({}) do |id, records|
          row = @store.find(id.value, question_id, @project)
          next unless row

          record = materialize(question_id, row)
          records[id.value] = record if record
        end
      end

      def materialize(question_id, row)
        actor = @session.actors([row.actor_id])[row.actor_id]
        return unless actor.respond_to?(:ref) && actor.ref == @context.graph.ref(:node, row.actor_node_id)

        inputs = @store.inputs(row.id)
        return if inputs.empty?

        considered = {}
        claims = []
        inputs.each do |assertion_id, claim_id, accepted|
          id = AssertionId.new(assertion_id)
          claim = @context.graph.ref(:node, claim_id)
          considered[id] = claim
          claims << claim if accepted
        end
        return unless @assertions.visible_snapshot?(considered)

        claims = claims.uniq.freeze
        ids = @store.selections(row.id)
        citations = @citations.for_history(ids)
        return unless citations.size == ids.size && citations.all? { |citation| citation.question_id == question_id }

        ref = @store.projection(@context, row, actor, claims, citations)
        return unless ref

        Resolution.new(ResolutionId.new(row.id), ref, question_id, row.action.to_sym, claims,
                       considered.freeze, ids.freeze, -row.actor_id, row.reason&.freeze, row.created_at.dup.freeze)
      end
    end
    private_constant :ResolutionReader
  end
end
