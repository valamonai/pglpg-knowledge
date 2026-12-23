# frozen_string_literal: true

module Pglpg
  module Knowledge
    class ViewReader < ResolutionReader
      def fetch(selector, operation, through)
        @store.transaction(@context) do
          raise AccessDenied unless @host.permissions.project?(**@scope) == true &&
                                    @host.projects.identity_domain(**@scope) == @domain

          results = []
          @host.questions.view_rows(context: @context, domain: @domain, **selector) do |rows|
            if operation == :reviews
              results.concat(current_views(rows))
            else
              results.concat(decision_views(rows, through, last_only: operation == :at))
            end
          end
          results.freeze
        end
      end

      private

      def current_views(rows)
        batch = @host.questions.review_rows(rows, **@scope, domain: @domain, registry: @registry, assertions: @assertions)
        items = @citations.for_inputs(batch.questions, batch.sources)
        evidence = items.group_by(&:question_id)
        @citations.with_counts(batch.questions.values, items:).map do |question|
          row = batch.rows.fetch(question.id.value)
          citations = evidence.fetch(question.id, [])
          candidates = candidates_for(question, batch.sources, citations)
          claims = candidates.index_by(&:claim)
          conflicts = question.conflicts.map do |left, right|
            ConflictView.new(question.id, claims.fetch(left), claims.fetch(right))
          end.freeze

          ids = [row.latest_resolution_id, row.effective_acceptance_id].compact.uniq
          records = visible(row, ids, current: current_inputs(question), evidence: citations.index_by(&:id))
          latest, effective = pointers(question, row, records)
          facts = facts_for(effective, candidates)
          ReviewView.new(apply(question, latest, effective), candidates, conflicts, latest, effective, facts)
        end
      end

      def decision_views(rows, through, last_only:)
        timelines = @store.timeline(rows.map(&:id), through:)
        rows.flat_map do |row|
          standing = nil
          events = timelines.fetch(row.id, []).map do |_, key, action|
            standing = @store.next_acceptance(standing, action.to_sym, key)
            [key, standing]
          end
          next [] if events.empty?

          # Select the global endpoint first. An invisible replacement cannot
          # turn an earlier decision into the answer at the requested time.
          events = events.last(1) if last_only
          snapshots = recorded_views(row, events.flatten.compact.uniq)
          events.filter_map do |latest_id, effective_id|
            latest = snapshots[latest_id]
            effective = snapshots[effective_id]
            next unless latest && (!effective_id || effective)

            DecisionView.new(latest.decision, effective&.decision, latest.candidates,
                             effective ? effective.accepted : [].freeze)
          end
        end
      end

      def recorded_views(row, ids)
        verified = {}
        visible(row, ids) { |event| pinned(row, event, verified) }
      end

      # Authorize the original revision and the claim considered then. Live
      # membership may now point elsewhere, or have disappeared altogether.
      def pinned(row, event, verified)
        decision, question, sources, citations = recorded_inputs(row, event, verified)
        return unless decision

        candidates = candidates_for(question, sources, citations)
        DecisionView.new(decision, nil, candidates, facts_for(decision, candidates))
      end

      def candidates_for(question, sources, citations)
        by_claim = citations.group_by(&:claim)
        question.candidates.map do |candidate|
          inputs = candidate.assertion_ids.map { |id| sources.fetch(id) }.freeze
          CandidateView.new(question.id, candidate.claim, candidate.statement, inputs,
                            by_claim.fetch(candidate.claim, []).freeze)
        end.freeze
      end

      def facts_for(decision, candidates)
        return [].freeze unless decision

        by_claim = candidates.index_by(&:claim)
        selected = decision.evidence.map(&:citation).group_by(&:claim)
        decision.claims.map do |claim|
          candidate = by_claim.fetch(claim)
          sources = candidate.assertions.index_by(&:assertion_id)
          originals = decision.considered.filter_map do |id, target|
            next unless claim == target

            original = sources[id] || @assertions.find(id) || raise(AccessDenied)
            original unless original.stance == :refutes
          end
          links = selected.fetch(claim, []).freeze
          AcceptedFact.new(decision.question_id, claim, candidate.statement, originals.freeze, links, decision)
        end.freeze
      end
    end
    private_constant :ViewReader
  end
end
