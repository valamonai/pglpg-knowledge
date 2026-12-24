# frozen_string_literal: true

module Pglpg
  module Knowledge
    Citation = Data.define(:id, :ref, :question_id, :claim, :reference, :supplied_by, :source_revision,
                           :stance, :actor_id, :created_at)
    CitationSuggestion = Data.define(:id, :question_id, :claim, :reference, :supplied_by, :source_revision,
                                     :stance, :actor_id, :created_at)

    class Citations
      def initialize(session, host, domain, scope, assertions, references, registry, &question)
        @session = session
        @host = host
        @store = host.citations
        @scope = scope
        @context = scope.fetch(:context)
        @partition = { identity_domain: domain, project_key: -scope.fetch(:project).to_s }.freeze
        @assertions = assertions
        @references = references
        @registry = registry
        @question = question
      end

      def find(id, draft: false)
        raise ArgumentError, "unexpected attribution ID" unless id.is_a?(draft ? SuggestionId : CitationId)

        read(ids: [id], draft:).first&.first
      end

      def for_claim(question_id:, claim:, draft: false)
        check_target!(question_id, claim)
        @store.transaction(@context) do
          question = @question.call(question_id)
          next [] unless question

          read(questions: [question], draft:).map(&:first).select { |item| item.claim == claim }
        end
      end

      def links(ids)
        raise ArgumentError, "expected an array of IDs" unless ids.is_a?(Array)

        read(ids: ids.grep(CitationId).uniq).to_h do |item, candidate|
          [item.id, CitationLink.new(@session.keys(candidate.statement).statement, item.stance)]
        end
      end

      def for_versions(version_ids, registry:)
        @store.transaction(@context) do
          refs = @host.references.for_versions(version_ids, **@partition)
          rows = authorized_rows(@partition.merge(reference_id: refs, draft: false), nil, false)
          next [[], nil] if rows.empty?

          batch = @host.questions.review_batch(rows.map(&:question_id).uniq, **@scope, registry:,
                                               domain: @partition.fetch(:identity_domain), assertions: @assertions)
          items = resolve(rows, batch.questions, false, sources: batch.sources)
          [items.map(&:first), batch]
        end
      end

      def for_inputs(questions, sources, ids: nil)
        return [] if questions.empty? || ids == []

        @store.transaction(@context) do
          filters = @partition.merge(question_id: questions.keys, draft: false)
          rows = authorized_rows(filters, ids, false)
          rows.empty? ? [] : resolve(rows, questions, false, sources:).map(&:first).freeze
        end
      end

      def for_history(ids)
        read(ids:).map(&:first)
      end

      def for_question(question)
        read(questions: [question]).map(&:first).freeze
      end

      def with_counts(questions, items: nil)
        return [] if questions.empty?

        grouped = (items || read(questions:).map(&:first)).group_by(&:question_id)
        questions.map do |question|
          items = grouped.fetch(question.id, [])
          by_claim = items.group_by(&:claim)
          candidates = question.candidates.map { |c| counted(c, by_claim.fetch(c.claim, [])) }
          counted(question, items).with(candidates: candidates.freeze)
        end
      end

      def confirm(id)
        suggestion = find(id, draft: true) or raise AccessDenied, "citation unavailable"
        create(question_id: suggestion.question_id, claim: suggestion.claim, reference_id: suggestion.reference.id,
               supplied_by: suggestion.supplied_by, stance: suggestion.stance, draft: false, suggestion:)
      end

      def create(question_id:, claim:, reference_id:, supplied_by:, stance:, draft:, suggestion: nil)
        check_target!(question_id, claim)
        raise ArgumentError, "expected a reference and supplying assertion ID" unless
          reference_id.is_a?(ReferenceId) && supplied_by.is_a?(AssertionId)
        raise ArgumentError, "unknown stance" unless PostgresCitations::STANCES.key?(stance)
        raise AccessDenied if draft && !@store.suggestions?

        write(question_id, draft:) do |actor|
          if suggestion
            raise AccessDenied if actor == suggestion.actor_id || find(suggestion.id, draft: true) != suggestion
          end

          input = authorize!(question_id, claim, reference_id, supplied_by, stance, draft)
          row, created = @store.append(@partition.merge(
            question_id: question_id.value, claim_id: claim.id, reference_id: reference_id.value,
            assertion_id: supplied_by.value.to_i, actor_id: actor, stance: stance.to_s,
            draft:, suggestion_id: suggestion&.id&.value
          ))
          id = logical_id(row)
          @store.project(id, **input, **@scope) if created && !draft
          # Recheck the created citation against freshly verified membership and grants.
          rows = authorized_rows(@partition.merge(question_id: question_id.value, draft:), [id], draft)
          raise AccessDenied if rows.empty?

          batch = question_inputs(question_id)
          result = resolve(rows, batch.questions, draft, sources: batch.sources).first&.first
          raise AccessDenied unless result && result.reference == input.fetch(:reference) && result.claim == claim

          [result, created]
        end
      end

      private

      def write(question_id, draft:)
        @session.transaction do |audit|
          @store.transaction(@context, write: true) do
            @context.trusted_writer
            @host.questions.with_evidence_lock(question_id, context: @context, domain: @partition[:identity_domain]) do |touch|
              result, created = yield actor_id
              if created
                touch.call unless draft
                action = draft ? :citation_suggested : :citation_created
                audit.call({ action:, citation_id: result.id }.freeze)
              end
              result
            end
          end
        end || raise(AdapterError, "host transaction rolled back")
      rescue AccessDenied, WriteRejected, NotTrusted, InvalidRef
        raise AccessDenied, "citation unavailable", cause: nil
      end

      def question_inputs(question_id)
        raise AccessDenied unless @host.permissions.project?(**@scope) == true &&
                                  @host.projects.identity_domain(**@scope) == @partition.fetch(:identity_domain)

        @host.questions.review_batch([question_id.value], **@scope,
                                     domain: @partition.fetch(:identity_domain), registry: @registry,
                                     assertions: @assertions)
      end

      def authorize!(question_id, claim, reference_id, supplied_by, stance, draft)
        batch = question_inputs(question_id)
        question = batch.questions[question_id.value]
        assertion = batch.sources[supplied_by]
        reference = @references.find(reference_id)
        candidate = target(question, claim, assertion, reference)
        raise AccessDenied unless candidate
        raise AccessDenied unless @store.supplies(@context, [reference.material], sources: [assertion.source]).include?([assertion.source, reference.material.ref])

        input = { candidate:, reference:, assertion:, stance: }.freeze
        grant = draft ? :suggest_citation? : :cite?
        policy = @host.permissions
        raise AccessDenied unless policy.respond_to?(grant) && policy.public_send(grant, **@scope, **input) == true

        input
      end

      def counted(record, items)
        record.with(counts: record.counts.with(evidence: items.map { |item| item.reference.id }.uniq.size))
      end

      def actor_id
        actor = @host.actors.current_id(**@scope)
        raise AccessDenied unless actor.is_a?(String) || actor.is_a?(Symbol) || actor.is_a?(Integer)
        raise AccessDenied if actor.to_s.strip.empty? || actor.to_s.include?("\0")

        -actor.to_s
      end

      def logical_id(row) = (row.draft ? SuggestionId : CitationId).new(row.id)

      def check_target!(id, claim)
        unless id.is_a?(QuestionId) && claim.is_a?(Ref) && claim.node? && claim.graph == @context.graph.name
          raise ArgumentError, "expected a question ID and claim node in this graph"
        end
      end

      # The supplying report may propose a rival answer to the same question.
      def target(question, claim, assertion, reference)
        return unless question && assertion && reference&.material&.pinned?
        return unless question.candidates.any? { |c| c.assertion_ids.include?(assertion.assertion_id) }

        question.candidates.find { |c| c.claim == claim }
      end

      def read(ids: nil, questions: nil, draft: false)
        return [] if ids == [] || (draft && !@store.suggestions?)

        @store.transaction(@context) do
          filters = @partition.merge(draft:)
          filters[:question_id] = questions.map { |q| q.id.value } if questions
          rows = authorized_rows(filters, ids, draft)
          next [] if rows.empty?

          questions ||= rows.map(&:question_id).uniq.filter_map { |id| @question.call(QuestionId.new(id)) }
          resolve(rows, questions.to_h { |q| [q.id.value, q] }, draft)
        end
      end

      def authorized_rows(filters, ids, draft)
        kind = draft ? :citation_suggestions : :citations
        type = draft ? SuggestionId : CitationId
        requested = ids || @store.ids(**filters).map { |id| type.new(id) }
        return [] if requested.empty?

        grants = @host.permissions.allowed_ids(**@scope, kind:, ids: requested.freeze)
        raise AccessDenied unless grants.is_a?(Array) && (grants - requested).empty?

        @store.rows(ids: grants, **filters)
      end

      def resolve(rows, questions, draft, sources: nil)
        unless sources
          sources = {}
          @assertions.each_current(rows.map { |row| AssertionId.new(row.assertion_id) }.uniq) do |assertion, _|
            sources[assertion.assertion_id] = assertion
          end
        end
        references = @references.find_many(rows.map { |row| ReferenceId.new(row.reference_id) })
        projections = @store.projections(@context, rows) unless draft
        inputs = rows.filter_map do |row|
          assertion = sources[AssertionId.new(row.assertion_id)]
          [row, assertion] if assertion
        end
        suppliers = inputs.map { |_, assertion| assertion.source }.uniq
        supplies = @store.supplies(@context, references.values.map(&:material), sources: suppliers)
        inputs.filter_map do |row, assertion|
          question = questions[row.question_id]
          claim = @context.graph.ref(:node, row.claim_id)
          reference = references[ReferenceId.new(row.reference_id)]
          candidate = target(question, claim, assertion, reference)
          next unless candidate

          next unless supplies.include?([assertion.source, reference.material.ref])

          attributes = { id: logical_id(row), question_id: question.id, claim:, reference:,
                         supplied_by: assertion.assertion_id, source_revision: assertion.source_revision,
                         stance: row.stance.to_sym, actor_id: -row.actor_id, created_at: row.created_at.dup.freeze }
          if draft
            [CitationSuggestion.new(**attributes), candidate]
          else
            ref, endpoint = projections[row.id]
            next unless endpoint == reference.ref

            [Citation.new(**attributes, ref:), candidate]
          end
        end
      end
    end
    private_constant :Citations
  end
end
