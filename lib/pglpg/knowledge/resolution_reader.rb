# frozen_string_literal: true

module Pglpg
  module Knowledge
    EvidenceSelection = Data.define(:citation_id, :excerpt) do
      def initialize(citation_id:, excerpt: nil)
        raise ArgumentError, "expected a CitationId" unless citation_id.is_a?(CitationId)
        raise ArgumentError, "expected an excerpt string" unless excerpt.nil? || excerpt.is_a?(String)

        excerpt = excerpt&.encode(Encoding::UTF_8)
        if excerpt && (!excerpt.valid_encoding? || excerpt.include?("\0"))
          raise ArgumentError, "expected valid excerpt text"
        end

        super(citation_id:, excerpt: excerpt&.freeze)
      rescue EncodingError
        raise ArgumentError, "expected valid excerpt text"
      end
    end

    DecisionEvidence = Data.define(:citation, :excerpt) do
      def citation_id = citation.id
    end

    Resolution = Data.define(:id, :ref, :question_id, :action, :claims, :considered, :citation_ids,
                             :actor_id, :reason, :created_at, :evidence) do
      alias decided_at created_at
      def assertion_ids = considered.keys.freeze
      def inspect = "#<Resolution #{action}>"
      alias to_s inspect
    end

    Review = Data.define(:question, :citations, :latest, :effective, :token) do
      # An already authorized review can supply the same narrow proof for
      # typed relations and other values that a scalar scan cannot classify.
      def single_acceptance_material
        return unless effective && latest&.id == effective.id && effective.action == :accept
        return unless effective.evidence.one? && question.candidates.one?

        candidate = question.candidates.first
        return unless candidate.assertion_ids.one? && candidate.refutation_ids.empty?
        return unless effective.claims == [candidate.claim] &&
                      effective.considered == {candidate.assertion_ids.first => candidate.claim}

        citation = effective.evidence.first.citation
        return unless citation.stance == :supports && citation.claim == candidate.claim &&
                      citation.supplied_by == candidate.assertion_ids.first

        citation.reference.material
      end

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

          recorded(row, @store.ids(id)) { |decision, *_| decision }.values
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

      def load_current(rows)
        raise AccessDenied unless @host.permissions.project?(**@scope) == true &&
                                  @host.projects.identity_domain(**@scope) == @domain

        @host.questions.review_rows(rows, **@scope, domain: @domain, registry: @registry, assertions: @assertions)
      end

      def snapshot(row)
        batch = load_current([row])
        question = batch.questions[row.id]
        return unless question

        citations = @citations.for_inputs(batch.questions, batch.sources)
        records = current_records(row, question, citations)
        latest, effective = pointers(question, row, records)
        question = apply(question, latest, effective)
        question = @citations.with_counts([question], items: citations).first
        token = signature(row, question, citations, latest, effective)
        review = Review.new(question, citations, latest, effective, token)
        yield review, batch if block_given?
        review
      end

      def observations_for(question, sources)
        question.candidates.each_with_object({}) do |candidate, inputs|
          record = Statements::Record.new(candidate.claim, candidate.statement)
          candidate.observation_ids.each { |key| inputs[key] = [sources.fetch(key), record].freeze }
        end.freeze
      end

      def actor_id
        id = @host.actors.current_id(**@scope)
        raise AccessDenied unless id.is_a?(String) || id.is_a?(Symbol) || id.is_a?(Integer)
        raise AccessDenied if id.to_s.strip.empty? || id.to_s.include?("\0")

        -id.to_s
      end

      def signature(row, question, citations, latest, effective, purpose: nil)
        candidates = question.candidates.map do |candidate|
          [candidate.claim.id, @session.keys(candidate.statement).statement.digest, candidate.observation_ids.map(&:value)]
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
          candidate.observation_ids.each { |key| claims[key] = candidate.claim }
        end
      end

      def pointer_ids(row)
        [row.latest_resolution_id, row.effective_acceptance_id].compact.uniq
      end

      def current_records(row, question, citations)
        ids = pointer_ids(row)
        return {} if ids.empty?

        visible(row, ids, current: current_inputs(question), evidence: citations.index_by(&:id))
      end

      def pointers(question, row, records = nil)
        ids = pointer_ids(row)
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
        result = QuestionReview.apply(question, decision)
        challenged = question.candidates.any? do |candidate|
          decision.accepted.include?(candidate.claim) &&
            candidate.refutation_ids.any? { |id| !latest.considered.key?(id) }
        end
        challenged ? result.with(state: :pending) : result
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

      def recorded(row, ids, batch: nil, citations: nil)
        question = batch&.questions&.fetch(row.id, nil)
        current = current_inputs(question) if question
        events = []
        each_visible_event(row.id => ids) { |event| events << event }
        claims_by_node = {}
        grouped = events.group_by do |event|
          event.inputs.to_h do |key, node, _|
            claim = claims_by_node.fetch(node) { claims_by_node[node] = @context.graph.ref(:node, node) }
            [AssertionId.new(key), claim]
          end
        end

        verified = {}
        grouped.each do |considered, group|
          reuse = considered == current && canonical_candidates?(question)
          pinned, sources = reuse ? [question, batch.sources] : recorded_scope(row, considered)
          next unless pinned

          selected_ids = group.flat_map(&:ids).uniq
          items = if reuse && citations
                    ids = selected_ids.to_set
                    citations.select { |item| ids.include?(item.id) }
                  else
                    @citations.for_inputs({ row.id => pinned }, sources, ids: selected_ids)
                  end
          evidence = items.index_by(&:id)
          group.each do |event|
            ids = event.ids.to_set
            next unless ids.all? { |id| evidence.key?(id) }

            decision = materialize(row, event, current: considered, evidence:)
            next unless decision

            verified[event.row.id] = yield(decision, pinned, sources, items.select { |item| ids.include?(item.id) })
          end
        end
        # Grouping input verification must preserve the visible event order.
        events.each_with_object({}) do |event, results|
          key = event.row.id
          results[key] = verified.fetch(key) if verified.key?(key)
        end
      end

      def canonical_candidates?(question)
        refs = question.candidates.map(&:claim)
        storage = Statements::GraphStorage.new(domain: @domain)
        records = storage.find_canonical_many(@context, refs, vocabulary: @registry.vocabulary)
        question.candidates.all? { |candidate| records[candidate.claim]&.statement == candidate.statement }
      end

      def recorded_scope(row, considered)
        pairs = @assertions.snapshot_pairs(considered)
        return unless pairs

        question = recorded_question(row, pairs)
        [question, pairs.transform_values(&:first)] if question
      end

      def materialize(question_row, event, current: {}, evidence: {})
        question_id = QuestionId.new(question_row.id)
        row = event.row
        inputs = event.inputs
        ids = event.ids
        considered = {}
        accepted_by_node = {}
        claims_by_node = {}
        historical = {}
        inputs.each do |assertion_id, claim_id, accepted|
          id = AssertionId.new(assertion_id)
          claim = claims_by_node.fetch(claim_id) { claims_by_node[claim_id] = @context.graph.ref(:node, claim_id) }
          considered[id] = claim
          historical[id] = claim unless current[id] == claim
          accepted_by_node[claim_id] = claim if accepted
        end
        # Current inputs already passed the host's provenance and question
        # scope checks. Apply the same checks to any pinned inputs left over.
        unless historical.empty?
          pairs = @assertions.snapshot_pairs(historical)
          return unless pairs && recorded_question(question_row, pairs)
        end

        claims = accepted_by_node.values.freeze
        missing = ids.reject { |id| evidence.key?(id) }
        evidence = evidence.merge(@citations.for_history(missing).index_by(&:id)) unless missing.empty?
        citations = ids.filter_map { |id| evidence[id] }
        return unless citations.size == ids.size && citations.all? do |citation|
          citation.question_id == question_id && considered.key?(citation.supplied_by) &&
            claims_by_node[citation.claim.id] == citation.claim
        end

        ref = event.projection(claims, citations)
        return unless ref

        selected = event.evidence.map { |item| DecisionEvidence.new(evidence.fetch(item.citation_id), item.excerpt) }.freeze
        Resolution.new(ResolutionId.new(row.id), ref, question_id, row.action.to_sym, claims,
                       considered.freeze, ids, -row.actor_id, row.reason&.freeze, row.created_at.dup.freeze, selected)
      end
    end
    private_constant :ResolutionReader
  end
end
