# frozen_string_literal: true

module Pglpg
  module Knowledge
    Resolution = Data.define(:id, :ref, :question_id, :action, :claims, :considered, :citation_ids,
                             :actor_id, :reason, :created_at) do
      alias decided_at created_at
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
          question = @question.call(id)
          next [] unless question

          row = @host.questions.review_row(id, context: @context, domain: @domain)
          next [] unless row

          visible(row, @store.ids(id), current: current_inputs(question)).values
        end
      end

      def impacts(citations, batch)
        @store.transaction(@context) do
          evidence = citations.index_by(&:id)
          @store.using_citations(@project, evidence.keys).flat_map do |id, affected|
            question = batch.questions[id]
            row = batch.rows[id]
            next [] unless row && question

            # Resolve the real pointers even if they used different evidence.
            ids = affected | [row.latest_resolution_id, row.effective_acceptance_id].compact
            records = visible(row, ids, current: current_inputs(question), evidence:)
            latest, effective = pointers(question, row, records)
            next [] unless latest

            affected.filter_map do |key|
              decision = records[key]
              next unless decision

              selected = decision.citation_ids.select { |cid| evidence.key?(cid) }.freeze
              DecisionImpact.new(decision, selected, decision.id == effective&.id, decision.id == latest.id)
            end
          end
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

      def signature(row, question, citations, latest, effective, purpose: nil)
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
        parts = [purpose, parts] if purpose
        @store.token(parts, **@scope, question:)
      end

      def current_inputs(question)
        question.candidates.each_with_object({}) do |candidate, claims|
          candidate.assertion_ids.each { |key| claims[key] = candidate.claim }
        end
      end

      def pointers(question, row, records = nil)
        ids = [row.latest_resolution_id, row.effective_acceptance_id].compact.uniq
        return [nil, nil] if ids.empty?

        records ||= visible(row, ids, current: current_inputs(question))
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

      def visible(question_row, ids, **verified)
        records = {}
        each_visible_event(question_row.id => ids) do |event|
          record = block_given? ? yield(event) : materialize(question_row, event, **verified)
          records[event.row.id] = record if record
        end
        records
      end

      def each_visible_event(requests)
        requested = requests.values.flatten.uniq.map { |id| ResolutionId.new(id) }.freeze
        return if requested.empty?

        grants = @host.permissions.allowed_ids(**@scope, kind: :resolutions, ids: requested)
        raise AccessDenied unless grants.is_a?(Array) && (grants - requested).empty?

        (requested & grants).each_slice(50) do |batch|
          events = if requests.one?
                     @store.events(@context, QuestionId.new(requests.keys.first), @project, batch)
                   else
                     @store.events_for(@context, requests.keys, @project, batch)
                   end
          actors = @session.actors(events.values.map { |event| event.row.actor_id })
          batch.each do |id|
            event = events[id.value]
            next unless event && !event.inputs.empty?

            row = event.row
            next unless requests.fetch(row.question_id).include?(id.value)

            actor = actors[row.actor_id]
            next unless actor.respond_to?(:ref) && actor.ref == @context.graph.ref(:node, row.actor_node_id)

            yield event
          end
        end
      end

      def recorded_question(row, pairs)
        @host.questions.recorded_question(row, pairs, **@scope, domain: @domain, registry: @registry)
      end

      def materialize(question_row, event, current: {}, evidence: {})
        question_id = QuestionId.new(question_row.id)
        row = event.row
        inputs = event.inputs
        ids = event.ids
        considered = {}
        claims = []
        inputs.each do |assertion_id, claim_id, accepted|
          id = AssertionId.new(assertion_id)
          claim = @context.graph.ref(:node, claim_id)
          considered[id] = claim
          claims << claim if accepted
        end
        historical = considered.reject { |key, claim| current[key] == claim }
        # Current inputs already passed the host's provenance and question
        # scope checks. Apply the same checks to any pinned inputs left over.
        unless historical.empty?
          pairs = @assertions.snapshot_pairs(historical)
          return unless pairs && recorded_question(question_row, pairs)
        end

        claims = claims.uniq.freeze
        citations = ids.filter_map { |id| evidence[id] }
        missing = ids.reject { |id| evidence.key?(id) }
        citations.concat(@citations.for_history(missing)) unless missing.empty?
        return unless citations.size == ids.size && citations.all? { |citation| citation.question_id == question_id }

        ref = event.projection(claims, citations)
        return unless ref

        Resolution.new(ResolutionId.new(row.id), ref, question_id, row.action.to_sym, claims,
                       considered.freeze, ids.freeze, -row.actor_id, row.reason&.freeze, row.created_at.dup.freeze)
      end
    end
    private_constant :ResolutionReader
  end
end
