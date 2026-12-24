# frozen_string_literal: true

module Pglpg
  module Knowledge
    # For a private, non-temporal projection whose trusted writer can see
    # every node and edge. All host permissions and exact path checks still
    # apply. Ordinary viewer contexts use the compiled, policy-scoped reader.
    module PrivatePaths
      def self.enabled?(context)
        context.is_a?(ScopedReads) && context.as_of.nil? && context.respond_to?(:unfiltered_knowledge_graph?) &&
          context.unfiltered_knowledge_graph? == true && Thread.current[ScopedReads::KEY].equal?(context)
      end

      def self.read(context, type, key, ids, outgoing: [], incoming: [], endpoints: nil)
        return [] if ids.empty? || endpoints == []

        context.trusted_writer
        db = context.graph.connection
        nodes = db.quote_table_name(context.graph.nodes_table)
        edges = db.quote_table_name(context.graph.edges_table)
        branches = []
        { source_id: outgoing, target_id: incoming }.each do |column, kinds|
          next if kinds.empty?

          other = column == :source_id ? :target_id : :source_id
          filter = "AND e.#{other} IN (#{endpoints.map { |id| Integer(id) }.uniq.join(",")})" if endpoints
          branches << <<~SQL
            SELECT items.key, items.id, e.type, t.id, t.properties ->> 'question_id'
            FROM items JOIN #{edges} e ON e.#{column} = items.id
            JOIN #{nodes} t ON t.id = e.#{other}
            WHERE e.type IN (#{kinds.map { |kind| db.quote(kind.to_s) }.join(",")}) #{filter}
          SQL
        end
        property = "properties ->> #{db.quote(key.to_s)}"
        db.select_rows(<<~SQL)
          WITH items AS (
            SELECT id, #{property} AS key FROM #{nodes}
            WHERE labels @> ARRAY[#{db.quote(type.to_s)}]::text[]
              AND #{property} IN (#{ids.map { |id| db.quote(id) }.join(",")})
          )
          #{branches.join(" UNION ALL ")}
        SQL
      end

      def self.targets(context, type, key, ids, kinds)
        paths = kinds.to_h { |kind| [kind.to_s, {}] }
        read(context, type, key, ids, outgoing: kinds).each do |id, node, kind, target, _|
          group = paths.fetch(kind)
          group[id] = group.key?(id) ? nil : [context.graph.ref(:node, node), context.graph.ref(:node, target)]
        end
        paths.values
      end
    end
    private_constant :PrivatePaths
  end
end
