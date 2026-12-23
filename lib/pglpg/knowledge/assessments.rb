# frozen_string_literal: true

module Pglpg
  module Knowledge
    Assessment = Data.define(:id, :assertion_id, :status, :reason, :actor_id, :created_at)

    class Assessments
      def initialize(session, host, domain, scope, assertions)
        @session = session
        @host = host
        @store = host.assessments or raise ConfigurationError, "configure an assessment store"
        @scope = scope
        @context = scope.fetch(:context)
        @partition = { identity_domain: domain, project_key: -scope.fetch(:project).to_s }.freeze
        @assertions = assertions
      end

      def append(id, status:, reason:)
        check_id!(id)
        raise ArgumentError, "unknown assessment status" unless PostgresAssessments::STATUSES.include?(status)
        unless reason.is_a?(String) && !reason.strip.empty? && !reason.include?("\0")
          raise ArgumentError, "a reason is required"
        end

        reason = -reason.strip
        @session.transaction do |audit|
          @store.transaction(@context, write: true) do
            @context.trusted_writer
            raise AccessDenied unless @session.assertion(id)

            @host.assertions.lock(id, context: @context, **@partition)
            with_question_lock(id) do
              assertion = @session.assertion(id) or raise AccessDenied
              allow_write!(assertion, status, reason)
              row = @store.append(@partition.merge(assertion_id: id.value.to_i, status: status.to_s,
                                                   reason:, actor_id: actor_id))
              result = materialize(row)
              raise AccessDenied if visible([row]).empty?

              audit.call({ action: :assertion_assessed, assertion_id: id, assessment_id: result.id }.freeze)
              result
            end
          end
        end || raise(AdapterError, "host transaction rolled back")
      rescue AccessDenied, InvalidRef, NotTrusted, WriteRejected
        raise AccessDenied, "assessment unavailable", cause: nil
      end

      def history(id)
        check_id!(id)
        @store.transaction(@context) do
          next [].freeze unless @session.assertion(id)

          visible(@store.history(id, context: @context, **@partition).to_a)
        end
      end

      def history_many(ids)
        raise ArgumentError, "expected an array of assertion IDs" unless ids.is_a?(Array)
        ids.each { |id| check_id!(id) }

        @store.transaction(@context) do
          requested = ids.map(&:value).to_set
          rows = @store.history_many(ids.uniq, context: @context, **@partition)
                       .select { |row| requested.include?(row.assertion_id.to_s) }
          next {}.freeze if rows.empty?

          with_history = rows.map { |row| AssertionId.new(row.assertion_id) }.uniq
          visible_ids = Set.new
          @assertions.each_original(with_history) { |assertion, _| visible_ids << assertion.assertion_id.value }
          granted = rows.select { |row| visible_ids.include?(row.assertion_id.to_s) }
          visible(granted).group_by(&:assertion_id).transform_values(&:freeze).freeze
        end
      end

      def current(id)
        check_id!(id)
        @store.transaction(@context) do
          next unless @session.assertion(id)

          visible(@store.latest([id], context: @context, **@partition).to_a).first
        end
      end

      def confirmed(ids, claims: false)
        raise ArgumentError, "expected an array of assertion IDs" unless ids.is_a?(Array)
        ids.each { |id| check_id!(id) }

        @store.transaction(@context) do
          rows = @store.verdicts(ids.uniq, context: @context, **@partition)
          inputs = {}
          @assertions.each_current(ids.uniq) do |assertion, claim|
            next if assertion.stance == :refutes

            inputs[assertion.assertion_id] = claims ? [assertion, claim].freeze : assertion
          end
          current = rows.select { |row| row.status == "confirmed" && inputs.key?(AssertionId.new(row.assertion_id)) }
          visible(current).to_h { |item| [item.assertion_id, inputs.fetch(item.assertion_id)] }.freeze
        end
      end

      private

      def check_id!(id)
        raise ArgumentError, "expected an AssertionId" unless id.is_a?(AssertionId)
      end

      def with_question_lock(id, &block)
        if @host.questions.is_a?(PostgresQuestions)
          @host.questions.with_assertion_evidence_lock(id, context: @context, domain: @partition[:identity_domain], &block)
        else
          yield
        end
      end

      def allow_write!(assertion, status, reason)
        policy = @host.permissions
        raise AccessDenied unless policy.respond_to?(:assess_assertion?) &&
                                  policy.assess_assertion?(**@scope, assertion:, status:, reason:) == true
      end

      def actor_id
        actor = @host.actors.current_id(**@scope)
        raise AccessDenied unless actor.is_a?(String) || actor.is_a?(Symbol) || actor.is_a?(Integer)
        raise AccessDenied if actor.to_s.strip.empty? || actor.to_s.include?("\0")

        -actor.to_s
      end

      def visible(rows)
        return [].freeze if rows.empty?

        requested = rows.map { |row| AssessmentId.new(row.id) }.freeze
        grants = @host.permissions.allowed_ids(**@scope, kind: :assessments, ids: requested)
        raise AccessDenied unless grants.is_a?(Array) && (grants - requested).empty?

        granted = grants.to_set
        rows.zip(requested).filter_map { |row, id| materialize(row) if granted.include?(id) }.freeze
      end

      def materialize(row)
        Assessment.new(AssessmentId.new(row.id), AssertionId.new(row.assertion_id), row.status.to_sym,
                       -row.reason, -row.actor_id, row.created_at.dup.freeze)
      end
    end
    private_constant :Assessments
  end
end
