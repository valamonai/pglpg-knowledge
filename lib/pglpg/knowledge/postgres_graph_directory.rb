# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Batch identity lookups for a fully visible private graph. These are
    # candidate references only. The session still authorizes every result.
    class PostgresGraphDirectory
      def initialize(context)
        unless context.is_a?(Pglpg::Context) && context.as_of.nil? &&
               context.respond_to?(:unfiltered_knowledge_graph?) && context.unfiltered_knowledge_graph? == true
          raise AccessDenied, "expected an unfiltered private graph"
        end
        context.trusted_writer
        @graph = context.graph
      end

      # Look up a label and a unique string property, using its partial index.
      # Fail closed if the host points this query at a non-unique key.
      def refs(label:, property:, values:)
        return {} if values.empty?

        db = @graph.connection
        key = "properties ->> #{db.quote(property.to_s)}"
        result = {}
        db.select_rows(<<~SQL).each do |value, id|
          SELECT #{key}, id FROM #{db.quote_table_name(@graph.nodes_table)}
          WHERE labels @> ARRAY[#{db.quote(label.to_s)}]::text[]
          AND #{key} IN (#{strings(db, values)})
        SQL
          raise AdapterError, "ambiguous graph property" if result.key?(value)

          result[value] = @graph.ref(:node, id)
        end
        result
      end

      def values(property:, refs:)
        return {} if refs.empty?

        db = @graph.connection
        db.select_rows(<<~SQL).to_h do |id, value|
          SELECT id, properties ->> #{db.quote(property.to_s)}
          FROM #{db.quote_table_name(@graph.nodes_table)} WHERE id IN (#{node_ids(refs)})
        SQL
          [@graph.ref(:node, id), value]
        end
      end

      # An embeddable subquery, so the database can join and paginate
      # candidate memberships without materializing unbounded inbound edges.
      def incoming_ids_sql(targets:, types:)
        db = @graph.connection
        return "SELECT NULL::bigint WHERE FALSE" if targets.empty? || types.empty?

        "SELECT source_id FROM #{db.quote_table_name(@graph.edges_table)} " \
          "WHERE target_id IN (#{node_ids(targets)}) AND type IN (#{strings(db, types)})"
      end

      private

      def node_ids(refs)
        refs.map do |ref|
          raise ArgumentError, "expected a node in this graph" unless ref.is_a?(Pglpg::Ref) && ref.node? && ref.graph == @graph.name

          Integer(ref.id)
        end.uniq.join(",")
      end

      def strings(db, values)
        values.map { |value| db.quote(value.to_s) }.uniq.join(",")
      end
    end
  end
end
