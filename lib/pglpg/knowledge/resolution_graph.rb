# frozen_string_literal: true

module Pglpg
  module Knowledge
    module ResolutionGraph
      def self.declare_on(dsl, agent:)
        dsl.node :ReviewQuestion do
          property :question_id, :string, required: true
          key :question_id
        end
        dsl.node :Resolution do
          property :resolution_id, :string, required: true
          key :resolution_id
        end
        dsl.edge :HAS_RESOLUTION, from: :ReviewQuestion, to: :Resolution
        dsl.edge :MADE, from: agent, to: :Resolution
        dsl.edge :ACCEPTS, from: :Resolution, to: :CanonicalStatement
        dsl.edge :USES_CITATION, from: :Resolution, to: :Citation
      end

      def project(id, context:, project:, question:, actor:, claims:, citations:, action:)
        attrs = @attributes.call(context:, project:, question:, actor:, claims:, citations:, action:)
        writer = context.trusted_writer
        key = { question_id: question.id.value }
        subject = context.find_node(:ReviewQuestion, **key)&.ref ||
                  writer.insert_node(:ReviewQuestion, properties: key, attrs: attrs.fetch(:question))
        ref = writer.insert_node(:Resolution, properties: { resolution_id: id }, attrs: attrs.fetch(:node))
        links = attrs.fetch(:links)
        writer.insert_edge(:HAS_RESOLUTION, from: subject, to: ref, attrs: links)
        writer.insert_edge(:MADE, from: actor.ref, to: ref, attrs: links)
        claims.each { |claim| writer.insert_edge(:ACCEPTS, from: ref, to: claim, attrs: links) }
        citations.each { |item| writer.insert_edge(:USES_CITATION, from: ref, to: item.ref, attrs: links) }
      end

      # Look up all endpoints for one batch. Checking paths independently
      # avoids multiplying every accepted claim by every selected citation.
      def projections(context, rows)
        return {} if rows.empty?

        query = context.match.node(:decision, :Resolution, resolution_id: rows.map(&:id))
        questions = endpoints(query.in(:HAS_RESOLUTION, :target)) { |question| question[:question_id] }
        actors = endpoints(query.in(:MADE, :target))
        accepted = endpoints(query.out(:ACCEPTS, :target))
        selected = endpoints(query.out(:USES_CITATION, :target))
        rows.each_with_object({}) do |row, result|
          targets = questions.fetch(row.id, [])
          next unless targets.one?

          ref, question_id = targets.first
          actor = context.graph.ref(:node, row.actor_node_id)
          next unless question_id == row.question_id && actors[row.id] == [[ref, actor]]

          result[row.id] = [ref, accepted.fetch(row.id, []), selected.fetch(row.id, [])]
        end
      end

      private

      def endpoints(query)
        size = [500, Pglpg.configuration.max_rows].min
        query = query.return(:decision, :target).limit(size)
        paths = {}
        offset = 0
        loop do
          page = query.offset(offset).to_a
          page.each do |path|
            decision = path.fetch(:decision)
            target = path.fetch(:target)
            value = block_given? ? yield(target) : target.ref
            (paths[decision[:resolution_id]] ||= []) << [decision.ref, value]
          end
          break if page.size < size

          offset += size
        end
        paths
      end
    end
    private_constant :ResolutionGraph
  end
end
