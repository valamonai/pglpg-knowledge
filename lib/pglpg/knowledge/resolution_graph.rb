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

      def projection(context, row, actor, claims, citations)
        node = context.find_node(:Resolution, resolution_id: row.id)
        question = context.find_node(:ReviewQuestion, question_id: row.question_id)
        return unless node && question

        root = context.match.node(:decision, ref: node.ref)
        return unless exact?(root.in(:HAS_RESOLUTION, :target), [question.ref])
        return unless exact?(root.in(:MADE, :target), [actor.ref])
        return unless exact?(root.out(:ACCEPTS, :target), claims)
        return unless exact?(root.out(:USES_CITATION, :target), citations.map(&:ref))

        node.ref
      end

      private

      def exact?(query, expected)
        refs = query.return(:target).to_a.map { |row| row.fetch(:target).ref }
        refs.size == expected.size && (expected - refs).empty?
      end
    end
    private_constant :ResolutionGraph
  end
end
