# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Historical evidence is deliberately separate from today's candidates.
    RetirementReview = Data.define(:current, :latest, :previous, :token) do
      def question = current.question
      def citations = current.candidates.flat_map(&:citations).freeze
      def inspect = "#<RetirementReview>"
      alias to_s inspect
    end

    class RetirementReader < ViewReader
      def build(row, submitting: false)
        return unless @host.permissions.project?(**@scope) == true &&
                      @host.projects.identity_domain(**@scope) == @domain

        id = QuestionId.new(row.id)
        policy = @host.permissions
        return unless permitted?(policy, :review_after_retirement?, question_id: id)
        return unless permitted?(policy, :review?, question_id: id)

        current = current_views([row]).first
        return unless current
        if current.latest
          # A successful concurrent reviewer may already have resolved it.
          raise StaleReview, "reload this question" if submitting
          return
        end

        pointers = [row.latest_resolution_id, row.effective_acceptance_id]
        return unless pointers.all? && @store.replay(id) == pointers

        # Selecting the last visible history entry could skip a hidden successor.
        latest, previous = recorded_views(row, pointers.uniq).values_at(*pointers)
        return unless latest && previous && previous.accepted.one?
        question = current.question
        return unless permitted?(@host.projects, :retirement_scope?, question:, latest:, previous:)

        history = [previous, latest].uniq
        return unless single_scope?(question, history)
        return unless actors_visible?([current, *history])

        statuses = verify_inputs(current, history)
        return unless statuses
        support = previous.accepted.first.citations.select { |item| item.stance == :supports }
        return unless support.any? && support.all? { |item| statuses[item.supplied_by] == :retired }

        return unless current.candidates.any? { |candidate| eligible?(candidate) }

        citations = current.candidates.flat_map(&:citations)
        purpose = ["retirement/v1", row.subject_id, row.property_id, row.scope_version, row.scope_canonical,
                   history.map { |view| evidence_key(view, statuses) }, citations.map { |item| citation_key(item) }]
        token = signature(row, question, citations, latest.decision, previous.decision, purpose:)
        RetirementReview.new(current, latest, previous, token)
      rescue AdapterError, InvalidRef
        # Unknown revision status or an unverifiable input cannot establish retirement.
        nil
      end

      private

      def permitted?(host, method, **args)
        host.respond_to?(method) && host.public_send(method, **@scope, **args) == true
      end

      def eligible?(candidate)
        ids = candidate.citations.select { |item| item.stance == :supports }.map(&:id)
        ids.any? && @session.validate(candidate.statement, stage: :acceptance, citation_ids: ids).valid?
      end

      def single_scope?(question, history)
        candidates = question.candidates + history.flat_map(&:candidates)
        versions = candidates.map { |candidate| candidate.statement.definition_version }.uniq
        versions.one? && @registry.rule(question.property, version: versions.first).cardinality == :single
      end

      def actors_visible?(views)
        candidates = views.flat_map(&:candidates)
        ids = [actor_id] + candidates.flat_map(&:assertions).map(&:actor_id) +
              candidates.flat_map(&:citations).map(&:actor_id)
        people = @session.actors(ids.uniq)
        ids.uniq.all? do |id|
          person = people[id]
          person.respond_to?(:ref) && person.ref.is_a?(Ref) && person.ref.node? && @context.find(person.ref)
        end
      end

      def verify_inputs(current, history)
        assertions = history.flat_map(&:candidates).flat_map(&:assertions).uniq(&:assertion_id)
        expected = history.flat_map { |view| view.decision.considered.to_a }.uniq
        # Check the current mapping even for a revision no longer in the index.
        mapped = {}
        @assertions.each_current(assertions.map(&:assertion_id)) do |assertion, claim|
          mapped[assertion.assertion_id] = claim.ref
        end
        return unless expected.all? { |id, claim| mapped[id] == claim }

        live = current_inputs(current.question)
        statuses = @host.questions.revision_statuses(assertions, **@scope)
        expected.each do |id, claim|
          case statuses.fetch(id)
          when :current then return unless live[id] == claim
          when :retired then return if live.key?(id)
          else return
          end
        end
        statuses
      end

      def evidence_key(view, statuses)
        decision = view.decision
        inputs = decision.considered.map { |id, claim| [id.value, claim.id, statuses.fetch(id)] }
        citations = view.candidates.flat_map(&:citations)
        [decision.id.value, decision.actor_id, decision.action, decision.claims.map(&:id), inputs,
         citations.map { |item| citation_key(item) }]
      end

      def citation_key(item)
        ref = item.reference
        [item.id.value, item.actor_id, item.claim.id, item.stance, item.supplied_by.value, item.source_revision,
         ref.id.value, ref.selector.canonical, ref.material.fingerprint]
      end
    end
    private_constant :RetirementReader

    class RetirementResolutions < Resolutions
      def open(id)
        @store.transaction(@context) do
          row = @host.questions.review_row(id, context: @context, domain: @domain)
          reader.build(row) if row
        end
      end

      def submit(question_id:, token:, action:, claims:, citation_ids:, reason:)
        write(question_id) do |row, audit|
          review = verified(row, token)
          raise InvalidDecision, "expected replacement or reaffirmation" unless %i[replace reaffirm].include?(action)
          raise InvalidDecision, "a reason is required" unless reason.is_a?(String) && !reason.strip.empty?

          reason = -reason.strip
          claims = selection(claims, Ref)
          ids = selection(citation_ids, CitationId)
          raise InvalidDecision, "select one claim and supporting evidence" unless claims.one? && ids.any?

          selected = validate!(review, action, claims, ids, reason, prior: review.previous.decision.claims)
          unless selected.all? { |citation| citation.claim == claims.first && citation.stance == :supports }
            raise InvalidDecision, "select only current support for the chosen claim"
          end

          args = { question: review.question, action:, claims:, citations: selected }.freeze
          authorize_correction!(args, reason, review)
          record(row, audit, args, reason, retirement: basis(review)) do
            authorize_correction!(args, reason, review)
            verified(row.reload, token)
          end
        end
      end

      private

      def authorize_correction!(args, reason, review)
        authorize!(:resolve?, **args, reason:)
        authorize!(:resolve_after_retirement?, **args, reason:, review:)
      end

      def reader
        RetirementReader.new(@session, @host, @domain, @scope, @assertions, @citations, @registry)
      end

      def verified(row, token)
        review = reader.build(row, submitting: true) or raise AccessDenied
        verify_token!(review, token)
        review
      end

      def basis(review)
        support = review.previous.accepted.first.citations.select { |item| item.stance == :supports }
        evidence = support.map do |item|
          { citation_id: item.id.value, assertion_id: item.supplied_by.value,
            source_revision: item.source_revision, fingerprint: item.reference.material.fingerprint }.freeze
        end
        { latest_id: review.latest.decision.id.value, effective_id: review.previous.decision.id.value,
          support: evidence.freeze }.freeze
      end
    end
    private_constant :RetirementResolutions
  end
end
