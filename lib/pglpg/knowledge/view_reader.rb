# frozen_string_literal: true

module Pglpg
  module Knowledge
    class ViewReader < ResolutionReader
      def fetch(selector, operation, through)
        @store.transaction(@context) do
          authorize_scope!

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

      def review_with_history(id, history:, statement: nil)
        @store.transaction(@context) do
          authorize_scope!

          options = { context: @context, domain: @domain, history_store: history ? @store : nil }
          row = if statement
            key = @session.keys(statement).scope
            @host.questions.review_row_for(statement, key, **options)
          else
            @host.questions.review_row(id, **options)
          end
          next unless row

          batch = load_current([row])
          question = batch.questions[row.id]
          next unless question

          citations = @citations.for_inputs(batch.questions, batch.sources)
          question = @citations.with_counts([question], items: citations).first
          view = current_view(question, row, batch.sources, citations)
          token = signature(row, view.question, citations, view.latest, view.effective)
          review = Review.new(view.question, citations, view.latest, view.effective, token)
          timeline = history && row.knowledge_has_history ? history_for(row, batch:, review:) : [].freeze
          ReviewWithHistory.new(review, view, timeline, observations_for(question, batch.sources))
        end
      end

      def history_for(row, batch:, review:)
        timelines = @store.timeline([row.id], through: nil)
        events = timelines.fetch(row.id, [])
        if events.one?
          snapshot = current_history_entry(batch, review, events.first)
          return [snapshot].freeze if snapshot
        end

        decision_views([row], nil, last_only: false, batch:, citations: review.citations, timelines:).freeze
      end

      def review_lock_inputs(id)
        @store.transaction(@context) do
          authorize_scope!
          row = @host.questions.review_row(id, context: @context, domain: @domain)
          next unless row

          batch = load_current([row])
          question = batch.questions[row.id]
          next unless question

          pairs = observations_for(question, batch.sources)
          unless @store.covered_history?(row.id, pairs.keys)
            bundle = review_with_history(id, history: true)
            next unless bundle

            pairs = bundle.assertions.dup
            question = bundle.review.question
            missing = bundle.history.flat_map { |snapshot| snapshot.decision.assertion_ids }.uniq - pairs.keys
            missing.each_slice(500) { |keys| pairs.merge!(@session.assertion_claims(keys)) }
            pairs.freeze
          end

          ReviewLockInputs.new(question.candidates.flat_map(&:observation_ids).freeze, pairs)
        end
      end

      def review_questions(ids)
        @store.transaction(@context) do
          authorize_scope!
          keys = ids.map(&:value).grep(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/)
          batch = @host.questions.review_batch(keys, **@scope, domain: @domain, registry: @registry, assertions: @assertions)
          items = question_observations(batch).index_by { |item| item.question.id }
          ids.each_with_object({}) { |id, results| results[id] = items[id] if items.key?(id) }.freeze
        end
      end

      def each_review_question
        @store.transaction(@context) do
          authorize_scope!
          @host.questions.each_review_row(context: @context, domain: @domain) do |rows|
            authorize_scope!
            question_observations(load_current(rows)).each { |item| yield item }
          end
        end
      end

      private

      def authorize_scope!
        raise AccessDenied unless @host.permissions.project?(**@scope) == true &&
                                  @host.projects.identity_domain(**@scope) == @domain
      end

      def question_observations(batch)
        current = batch.questions.transform_values { |question| current_inputs(question) }
        requests = batch.questions.keys.to_h { |id| [id, pointer_ids(batch.rows.fetch(id))] }
        events = []
        each_visible_event(requests) { |event| events << event }
        ids = events.flat_map(&:ids).uniq
        evidence = @citations.for_inputs(batch.questions, batch.sources, ids:).index_by(&:id)
        records = events.to_h do |event|
          id = event.row.question_id
          row = batch.rows.fetch(id)
          [event.row.id, materialize(row, event, current: current.fetch(id), evidence:)]
        end

        batch.questions.values.map do |question|
          row = batch.rows.fetch(question.id.value)
          latest, effective = pointers(question, row, records)
          QuestionObservations.new(apply(question, latest, effective), observations_for(question, batch.sources))
        end
      end

      def current_views(rows)
        batch = load_current(rows)
        items = @citations.for_inputs(batch.questions, batch.sources)
        evidence = items.group_by(&:question_id)
        @citations.with_counts(batch.questions.values, items:).map do |question|
          row = batch.rows.fetch(question.id.value)
          current_view(question, row, batch.sources, evidence.fetch(question.id, []))
        end
      end

      def current_view(question, row, sources, citations)
        candidates = candidates_for(question, sources, citations)
        claims = candidates.index_by(&:claim)
        conflicts = question.conflicts.map do |left, right|
          ConflictView.new(question.id, claims.fetch(left), claims.fetch(right))
        end.freeze

        records = current_records(row, question, citations)
        latest, effective = pointers(question, row, records)
        facts = facts_for(effective, candidates)
        ReviewView.new(apply(question, latest, effective), candidates, conflicts, latest, effective, facts)
      end

      def current_history_entry(batch, review, event)
        _, id, action = event
        decision = review.latest
        return unless decision&.id&.value == id

        standing = @store.next_acceptance(nil, action.to_sym, id)
        return unless review.effective&.id&.value == standing

        question = batch.questions.fetch(review.question.id.value)
        return unless decision.considered == current_inputs(question) && canonical_candidates?(question)

        selected = decision.evidence.map(&:citation)
        citations = review.citations.select { |item| decision.citation_ids.include?(item.id) }
        return unless selected.to_set == citations.to_set

        candidates = candidates_for(question, batch.sources, citations)
        DecisionView.new(decision, review.effective, candidates, facts_for(review.effective, candidates))
      end

      def decision_views(rows, through, last_only:, batch: nil, citations: nil, timelines: nil)
        timelines ||= @store.timeline(rows.map(&:id), through:)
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
          snapshots = recorded_views(row, events.flatten.compact.uniq, batch:, citations:)
          events.filter_map do |latest_id, effective_id|
            latest = snapshots[latest_id]
            effective = snapshots[effective_id]
            next unless latest && (!effective_id || effective)

            DecisionView.new(latest.decision, effective&.decision, latest.candidates,
                             effective ? effective.accepted : [].freeze)
          end
        end
      end

      def recorded_views(row, ids, batch: nil, citations: nil)
        recorded(row, ids, batch:, citations:) do |decision, question, sources, citations|
          candidates = candidates_for(question, sources, citations)
          DecisionView.new(decision, nil, candidates, facts_for(decision, candidates))
        end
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
        considered = decision.considered.each_with_object(Hash.new { |items, key| items[key] = [] }) do |(id, claim), items|
          items[claim] << id
        end
        available = candidates.flat_map(&:assertions).index_by(&:assertion_id)
        needed = decision.claims.flat_map { |claim| considered[claim] }.uniq - available.keys
        @assertions.each_original(needed) { |assertion, _| available[assertion.assertion_id] = assertion }

        decision.claims.map do |claim|
          candidate = by_claim.fetch(claim)
          originals = considered[claim].filter_map do |id|
            original = available.fetch(id) { raise AccessDenied }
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
