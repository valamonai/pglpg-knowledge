# frozen_string_literal: true

module Pglpg
  module Knowledge
    class Session
      include SourceQueries

      def initialize(registry, context, project, host)
        raise AccessDenied unless host.is_a?(Host) && context.is_a?(Context) && context.viewer && project

        @registry = registry
        @host = host
        @scope = { context:, project: project.is_a?(String) ? -project : project }.freeze
        @statements = registry.vocabulary.for(context)
        authorize!
        domain = host.projects.identity_domain(**@scope)
        unless domain.is_a?(String) && !domain.strip.empty?
          raise ConfigurationError, "expected a nonblank identity domain"
        end

        @domain = -domain
        freeze
      end

      def keys(statement)
        authorize!
        raise ArgumentError, "expected a statement" unless statement.is_a?(Statements::Statement)

        @registry.rule(statement.property, version: statement.definition_version)
        checked = @statements.build(**statement.to_attributes)
        vocab = @registry.vocabulary
        Keys.new(vocab.identity_key(checked, domain: @domain), vocab.scope_key(checked, domain: @domain))
      end

      def validate(input, stage:, accepted: [], citation_ids: [])
        authorize!
        Validator.new(@registry, @statements, stage).validate(input, accepted:) do |statement|
          next false unless @host.citations

          target = @registry.vocabulary.identity_key(statement, domain: @domain)
          links = @host.citations.is_a?(PostgresCitations) ? citations.links(citation_ids) : batch(:citations, citation_ids)
          links.values.any? do |link|
            link.is_a?(CitationLink) && link.stance == :supports && link.statement_key == target
          end
        end
      end

      def record(...)
        assertions.record(...)
      end

      def record_many(source_revision:, records:)
        assertions.record_many(source_revision:, records:)
      end

      def assertion(id) = assertions.find(id)
      # Verify the original record and current target together. A batch does
      # not grant access to hidden assertions or expose their positions.
      def assertion_claims(ids)
        unless ids.is_a?(Array) && ids.size <= 500 && ids.all?(AssertionId)
          raise ArgumentError, "expected up to 500 assertion IDs"
        end

        result = {}
        assertions(batch: true).each_current(ids.uniq) do |item, current|
          result[item.assertion_id] = [item, current].freeze
        end
        result.freeze
      end

      def current_claim(id) = assertions.find(id, current: true)
      def reproject(id) = assertions.reproject(id)

      def assess_assertion(assertion_id:, status:, reason:)
        assessments.append(assertion_id, status:, reason:)
      end

      def assessments_for(assertion_id) = assessments.history(assertion_id)
      def assessments_for_many(assertion_ids) = assessments(batch: true).history_many(assertion_ids)
      def assertion_assessment(assertion_id) = assessments.current(assertion_id)
      def confirmed_assertions(ids) = assessments.confirmed(ids)
      def confirmed_assertion_claims(ids) = assessments.confirmed(ids, claims: true)

      def actors(ids) = batch(:actors, ids)
      def projects(ids) = batch(:projects, ids)
      def sources(ids) = batch(:sources, ids)

      def materials(ids)
        return batch(:materials, ids) unless @host.references

        references.materials(ids)
      end

      def locate(material:, selector:) = references.locate(material:, selector:)
      def reference(id) = references.find(id)
      def references_by_id(ids) = references.find_many(ids)
      def references_for(version_id) = references.for_version(version_id)

      def cite(question_id:, claim:, reference_id:, supplied_by:, stance:)
        citations.create(question_id:, claim:, reference_id:, supplied_by:, stance:, draft: false)
      end

      def suggest_citation(question_id:, claim:, reference_id:, supplied_by:, stance:)
        citations.create(question_id:, claim:, reference_id:, supplied_by:, stance:, draft: true)
      end

      def confirm_citation(id) = citations.confirm(id)
      def citation(id) = citations.find(id)
      def citation_suggestion(id) = citations.find(id, draft: true)
      def citations_for(question_id:, claim:) = citations.for_claim(question_id:, claim:)
      def citation_suggestions_for(question_id:, claim:) = citations.for_claim(question_id:, claim:, draft: true)

      def questions = question_query(evidence: true)

      def refresh_queue!
        authorize!
        raise AccessDenied unless @host.permissions.respond_to?(:refresh_queue?)
        raise ConfigurationError, "expected PostgreSQL questions" unless @host.questions.is_a?(PostgresQuestions)

        fetch_questions(:refresh, {}, evidence: true)
      end

      def views(subject: nil, property: nil, question_id: nil)
        Views.new(@scope.fetch(:context).graph.name, subject:, property:, question_id:) do |selector, operation, through|
          raise ConfigurationError, "configure a resolution store" unless @host.resolutions

          ViewReader.new(self, @host, @domain, @scope, assertions, citations, @registry).fetch(selector, operation, through)
        end
      end

      def accepted_facts(subjects: nil, property: nil, question_ids: nil, object: nil, limit: 50, offset: 0)
        raise ConfigurationError, "configure a resolution store" unless @host.resolutions

        reader = AcceptedFacts.new(self, @host, @domain, @scope, assertions(batch: true), citations, @registry)
        reader.page(subjects:, property:, question_ids:, object:, limit:, offset:)
      end

      def review(question_id) = resolutions.review(question_id)

      def review_with_history(question_id, history: true)
        review_reader.review_with_history(question_id, history:)
      end

      def review_with_history_for(statement, history: true)
        review_reader.review_with_history(nil, history:, statement:)
      end

      # Lock discovery only. Never exposes a token or implies that a
      # previous decision is visible. Includes visible historical suppliers.
      def review_lock_inputs(question_id) = review_reader.review_lock_inputs(question_id)

      def review_questions(question_ids)
        unless question_ids.is_a?(Array) && question_ids.size <= 500 && question_ids.all?(QuestionId)
          raise ArgumentError, "expected up to 500 question IDs"
        end

        review_reader.review_questions(question_ids)
      end

      def each_review_question(&block)
        return enum_for(:each_review_question) unless block

        review_reader.each_review_question(&block)
      end

      def resolutions_for(question_id) = resolutions.history(question_id)
      def rebuild_resolutions(question_id) = resolutions.rebuild(question_id)

      # A host that edits citations before submitting may supply a callable
      # token. It receives the locked review and its observations, with the
      # decision history as a third argument if the callable declares arity 3.
      # The host verifies the expected edits before returning the locked token.
      def resolve(question_id:, token:, action:, claims: [], citation_ids: [], evidence: nil, reason: nil)
        resolutions.resolve(question_id:, token:, action:, claims:, citation_ids:, evidence:, reason:)
      end

      def review_after_retirement(question_id)
        return unless @host.resolutions

        resolutions(RetirementResolutions).open(question_id)
      rescue AccessDenied, InvalidRef
        nil
      end

      def resolve_after_retirement(question_id:, token:, action:, claims:, citation_ids:, reason:)
        raise AccessDenied, "decision unavailable" unless @host.resolutions

        resolutions(RetirementResolutions).submit(question_id:, token:, action:, claims:, citation_ids:, reason:)
      end

      def transaction
        raise ArgumentError, "a transaction block is required" unless block_given?

        authorize!
        @host.transactions.transaction(**@scope) do
          authorize!
          open = true
          append = lambda do |event|
            raise AdapterError, "transaction has ended" unless open

            authorize!
            @host.audit.append(**@scope, event:)
          end
          begin
            yield append
          ensure
            open = false
          end
        end
      end

      private

      def question_query(evidence:)
        Questions.new(@scope.fetch(:context).graph.name) do |operation, filters|
          fetch_questions(operation, filters, evidence:)
        end
      end

      def fetch_questions(operation, filters, evidence:)
        authorize!
        adapter = @host.questions
        return adapter.fetch(**@scope, operation:, filters:) unless adapter.is_a?(PostgresQuestions)

        if evidence && %i[list find].include?(operation) && @host.citations.is_a?(PostgresCitations)
          reader = citations
        end
        decisions = resolutions if evidence && @host.resolutions
        adapter.fetch(**@scope, operation:, filters:, domain: @domain, registry: @registry, assertions: assertions,
                      citations: reader, resolutions: decisions, host_snapshot: @host.resolutions.nil?) do
          # A count can be served without a single assertion lookup.
          authorize!
          raise AccessDenied unless @host.projects.identity_domain(**@scope) == @domain
          if operation == :refresh && @host.permissions.refresh_queue?(**@scope) != true
            raise AccessDenied
          end
        end
      end

      def review_reader
        raise ConfigurationError, "configure a resolution store" unless @host.resolutions

        ViewReader.new(self, @host, @domain, @scope, assertions(batch: true), citations, @registry)
      end

      def resolutions(reader = Resolutions)
        raise ConfigurationError, "configure a resolution store" unless @host.resolutions

        reader.new(self, @host, @domain, @scope, assertions(batch: true), citations, @registry) do |id|
          question_query(evidence: false).find(id)
        end
      end

      def citations
        raise ConfigurationError, "configure a citation store" unless @host.citations.is_a?(PostgresCitations)

        # Resolve eligibility without recursively loading evidence counts.
        Citations.new(self, @host, @domain, @scope, assertions(batch: true), references, @registry) do |id|
          question_query(evidence: false).find(id)
        end
      end

      def references
        authorize!
        raise AccessDenied unless @host.projects.identity_domain(**@scope) == @domain

        References.new(self, @host, @domain, @scope) { |ids| batch(:materials, ids) }
      end

      def assertions(batch: false)
        authorize!
        raise AccessDenied unless @host.projects.identity_domain(**@scope) == @domain

        Assertions.new(self, @registry, @host, @domain, @scope, batch:)
      end

      def assessments(batch: false)
        Assessments.new(self, @host, @domain, @scope, assertions(batch:))
      end

      # Never cache a membership decision in a long-lived query or session.
      def authorize!
        raise AccessDenied unless @host.permissions.project?(**@scope) == true
      end

      def batch(kind, ids)
        authorize!
        raise ArgumentError, "expected an array of IDs" unless ids.is_a?(Array)

        requested = ids.map do |id|
          case id
          when String then -id
          when Integer, Symbol, AssertionId, QuestionId then id
          else raise ArgumentError, "expected stable IDs"
          end
        end.uniq.freeze
        return {} if requested.empty?

        if kind == :materials && @host.permissions.respond_to?(:visible_materials)
          records = @host.permissions.visible_materials(**@scope, ids: requested)
          raise AdapterError, "expected materials by ID" unless records.is_a?(Hash)

          return records.slice(*requested)
        end

        allowed = @host.permissions.allowed_ids(**@scope, kind:, ids: requested)
        raise AccessDenied unless allowed.is_a?(Array) && (allowed - requested).empty?

        permitted = (requested & allowed).freeze
        return {} if permitted.empty?

        records = @host.public_send(kind).fetch_many(**@scope, ids: permitted)
        raise AdapterError, "expected a hash keyed by ID" unless records.is_a?(Hash)

        records.slice(*permitted)
      end
    end
  end
end
