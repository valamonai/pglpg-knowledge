# frozen_string_literal: true

module Pglpg
  module Knowledge
    class StaleReview < StandardError; end
    class InvalidDecision < ArgumentError; end

    class Resolutions < ResolutionReader
      CHOICES = %i[accept replace reaffirm].freeze
      ACTIONS = (CHOICES + %i[request_evidence dispute revoke]).freeze

      def resolve(question_id:, token:, action:, claims:, citation_ids:, evidence:, reason:)
        raise InvalidDecision, "unknown action" unless ACTIONS.include?(action)
        raise InvalidDecision, "expected a reason string" unless reason.nil? || reason.is_a?(String)

        reason = reason&.strip
        reason = reason.empty? ? nil : -reason if reason
        claims = selection(claims, Ref)
        citation_ids = selection(citation_ids, CitationId)
        unless evidence.nil?
          raise InvalidDecision, "select evidence once" unless citation_ids.empty?

          evidence = selection(evidence, EvidenceSelection)
          citation_ids = selection(evidence.map(&:citation_id), CitationId)
        end
        write(question_id) do |row, audit|
          if token.respond_to?(:call)
            current = snapshot(row) do |review, batch|
              callback_args = [review, observations_for(review.question, batch.sources)]
              arity = token.respond_to?(:arity) ? token.arity : token.method(:call).arity
              if arity == 3
                reader = ViewReader.new(@session, @host, @domain, @scope, @assertions, @citations, @registry)
                callback_args << reader.history_for(row, batch:, review:)
              end
              token = token.call(*callback_args)
            end
            check_review!(row, current, token)
          else
            current = check_snapshot!(row, token)
          end
          question = current.question
          selected = validate!(current, action, claims, citation_ids, reason)
          args = { question:, action:, claims:, citations: selected }.freeze
          authorize!(:resolve?, **args, reason:)
          record(row, audit, args, reason, evidence:) { check_snapshot!(row.reload, token) }
        end
      end

      def rebuild(question_id)
        write(question_id) do |row, audit|
          authorize!(:rebuild_resolutions?, question_id:)
          latest, effective = @store.replay(question_id)
          if latest != row.latest_resolution_id || effective != row.effective_acceptance_id
            row.update!(latest_resolution_id: latest, effective_acceptance_id: effective)
            audit.call({ action: :resolution_pointers_rebuilt, question_id: }.freeze)
          end
          true
        end
      end

      private

      def record(row, audit, args, reason, retirement: nil, evidence: nil)
        author = actor_id
        actor = @session.actors([author])[author]
        raise AccessDenied unless actor.respond_to?(:ref) && actor.ref.is_a?(Ref) && actor.ref.node?

        # Recheck after policy callbacks, before appending any durable state.
        yield
        action = args.fetch(:action)
        evidence ||= args.fetch(:citations).map { |citation| EvidenceSelection.new(citation_id: citation.id) }
        id = @store.append(question: args.fetch(:question), claims: args.fetch(:claims), evidence:,
                           action: action.to_s, actor_id: author, actor_node_id: actor.ref.id,
                           project_key: @project.to_s, reason:)
        @store.project(id, **@scope, **args, actor:)
        result = visible_record(row, id, evidence, retirement:) or raise AccessDenied
        effective = @store.next_acceptance(row.effective_acceptance_id, action, id)
        row.update!(latest_resolution_id: id, effective_acceptance_id: effective)
        event = { action: :resolution_recorded, resolution_id: result.id, question_id: result.question_id }
        event[:retirement] = retirement if retirement
        acknowledged = audit.call(event.freeze)
        raise AdapterError, "retirement audit was not acknowledged" if retirement && acknowledged != true

        result
      end

      def visible_record(row, id, evidence, retirement:)
        return visible(row, [id])[id] if retirement

        batch = load_current([row])
        question = batch.questions[row.id]
        return visible(row, [id])[id] unless question

        citations = @citations.for_inputs(batch.questions, batch.sources, ids: evidence.map(&:citation_id))
        visible(row, [id], current: current_inputs(question), evidence: citations.index_by(&:id))[id]
      end

      def write(id)
        @session.transaction do |audit|
          @store.transaction(@context, write: true) do
            @context.trusted_writer
            row = @host.questions.review_row(id, context: @context, domain: @domain, lock: true)
            raise AccessDenied unless row

            yield row, audit
          end
        end || raise(AdapterError, "host transaction rolled back")
      rescue AccessDenied, WriteRejected, NotTrusted, InvalidRef
        raise AccessDenied, "decision unavailable", cause: nil
      rescue ActiveRecord::StaleObjectError
        raise StaleReview, "reload this question", cause: nil
      end

      def authorize!(method, **args)
        policy = @host.permissions
        raise AccessDenied unless policy.respond_to?(method) && policy.public_send(method, **@scope, **args) == true
      end

      def check_snapshot!(row, token)
        check_review!(row, snapshot(row), token)
      end

      def check_review!(row, current, token)
        raise AccessDenied unless current

        verify_token!(current, token)

        expected = [row.latest_resolution_id, row.effective_acceptance_id]
        actual = [current.latest&.id&.value, current.effective&.id&.value]
        raise AccessDenied unless actual == expected && @store.replay(current.question.id) == expected

        current
      end

      def verify_token!(current, token)
        unless token.is_a?(String) && token.bytesize == current.token.bytesize &&
               OpenSSL.fixed_length_secure_compare(token, current.token)
          raise StaleReview, "reload this question"
        end
      end

      def selection(values, type)
        unless values.is_a?(Array) && values.all? { |item| item.is_a?(type) } && values.uniq.size == values.size
          raise InvalidDecision, "expected distinct typed selections"
        end

        values.dup.freeze
      end

      def validate!(current, action, claims, ids, reason, prior: current.effective&.claims || [])
        case action
        when :accept
          raise InvalidDecision, "an answer is already accepted" unless prior.empty?
        when :replace, :reaffirm, :revoke
          raise InvalidDecision, "no standing answer" if prior.empty?
          same = prior.to_set == claims.to_set
          raise InvalidDecision, "expected a different answer" if action == :replace && same
          raise InvalidDecision, "expected the standing answer" if action == :reaffirm && !same
        end
        if !reason && (%i[request_evidence replace].include?(action) || (action == :dispute && @store.dispute_reason?))
          raise InvalidDecision, "a reason is required"
        end
        if CHOICES.include?(action)
          raise InvalidDecision, "select at least one claim" if claims.empty?
        elsif !claims.empty?
          raise InvalidDecision, "this action takes no claims"
        end

        available = current.citations.to_h { |item| [item.id, item] }
        selected = ids.map { |id| available.fetch(id) { raise AccessDenied } }.freeze
        candidates = current.question.candidates.to_h { |item| [item.claim, item.statement] }
        statements = claims.map { |claim| candidates.fetch(claim) { raise AccessDenied } }
        if current.is_a?(Review) && !statements.empty?
          builder = @registry.vocabulary.for(@context)
          supports = review_support(selected, candidates)
        end
        statements.each do |statement|
          others = statements - [statement]
          result = if builder
                     Validator.new(@registry, builder, :acceptance).validate(statement, accepted: others, &supports)
                   else
                     @session.validate(statement, stage: :acceptance, accepted: others, citation_ids: ids)
                   end
          raise InvalidDecision, "selection failed: #{result.errors.map(&:rule).join(', ')}" unless result.valid?
        end
        selected
      end

      def review_support(citations, candidates)
        # The locked review already verified all supplying assertions, references
        # and citation projections. The second snapshot checks them again after policy.
        vocabulary = @registry.vocabulary
        supported_keys = nil
        lambda do |input|
          supported_keys ||= begin
            claims = citations.filter_map { |citation| citation.claim if citation.stance == :supports }
            claims.uniq.to_set { |claim| vocabulary.identity_key(candidates.fetch(claim), domain: @domain) }
          end
          supported_keys.include?(vocabulary.identity_key(input, domain: @domain))
        end
      end
    end
    private_constant :Resolutions
  end
end
