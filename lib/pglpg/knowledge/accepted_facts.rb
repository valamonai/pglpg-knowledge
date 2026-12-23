# frozen_string_literal: true

module Pglpg
  module Knowledge
    AcceptedPage = Data.define(:facts, :overflow) do
      alias overflow? overflow
    end

    # A bounded current read. Selection, authorization and the overflow probe
    # share one snapshot. Never count a raw candidate toward the result limit.
    class AcceptedFacts < ViewReader
      MAX = 500
      BATCH = 50

      def page(subjects:, property:, question_ids:, object:, limit:, offset:)
        raise ArgumentError, "expected limit in 1..#{MAX}" unless limit.is_a?(Integer) && limit.between?(1, MAX)
        raise ArgumentError, "expected a nonnegative offset" unless offset.is_a?(Integer) && offset >= 0
        raise ArgumentError, "expected an object node" if !object.nil? && !node?(object)

        selection = selector(subjects, property, question_ids)
        db = @context.graph.connection
        db.uncached do
          @store.transaction(@context) do
            unless ["repeatable read", "serializable"].include?(db.select_value("SHOW transaction_isolation"))
              raise AdapterError, "accepted facts require repeatable read or serializable isolation"
            end
            raise AccessDenied unless @host.permissions.project?(**@scope) == true &&
                                      @host.projects.identity_domain(**@scope) == @domain

            facts = []
            @host.questions.fact_rows(context: @context, domain: @domain, size: BATCH, **selection) do |rows|
              each_fact(rows) do |fact|
                next if object && fact.value != object
                if offset.positive?
                  offset -= 1
                  next
                end

                facts << fact
                break if facts.size > limit
              end
              break if facts.size > limit
            end
            AcceptedPage.new(facts.take(limit).freeze, facts.size > limit)
          end
        end
      end

      private

      def node?(ref)
        ref.is_a?(Ref) && ref.node? && ref.graph == @context.graph.name
      end

      def selector(subjects, property, ids)
        keys = subjects.nil? ? ids : subjects
        raise ArgumentError, "expected up to #{MAX} identifiers" unless keys.is_a?(Array) && keys.size <= MAX

        if ids.nil? && property.is_a?(Symbol) && keys.all? { |ref| node?(ref) }
          { subject_ids: keys.map(&:id).uniq, property:, question_ids: nil }
        elsif subjects.nil? && property.nil? && keys.all? { |id| id.is_a?(QuestionId) }
          # As in a single view, do not let PostgreSQL normalize malformed UUIDs.
          valid = keys.map(&:value).uniq.grep(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/)
          { subject_ids: nil, property: nil, question_ids: valid }
        else
          raise ArgumentError, "expected subjects and property, or question_ids"
        end
      end

      def each_fact(rows)
        requests = rows.each_with_object({}) do |row, result|
          next unless row.latest_resolution_id && row.effective_acceptance_id

          result[row.id] = [row.latest_resolution_id, row.effective_acceptance_id].uniq
        end
        events = []
        each_visible_event(requests) { |event| events << event }
        granted = events.to_h { |event| [event.row.id, event] }
        eligible = rows.select do |row|
          ids = requests[row.id]
          ids && ids.all? { |id| granted[id]&.row&.question_id == row.id }
        end
        return if eligible.empty?

        batch = @host.questions.review_rows(eligible, **@scope, domain: @domain, registry: @registry, assertions: @assertions)
        ids = events.flat_map(&:ids).uniq
        items = @citations.for_inputs(batch.questions, batch.sources, ids:)
        evidence = items.index_by(&:id)
        by_question = items.group_by(&:question_id)
        eligible.each do |row|
          question = batch.questions[row.id]
          next unless question

          inputs = current_inputs(question)
          records = {}
          requests.fetch(row.id).each do |id|
            event = granted.fetch(id)
            next unless event.ids.all? { |key| evidence.key?(key) }

            records[id] = materialize(row, event, current: inputs, evidence:)
          end
          _, effective = pointers(question, row, records)
          next unless effective

          candidates = candidates_for(question, batch.sources, by_question.fetch(question.id, []))
          facts_for(effective, candidates).each { |fact| yield fact }
        end
      end
    end
    private_constant :AcceptedFacts
  end
end
