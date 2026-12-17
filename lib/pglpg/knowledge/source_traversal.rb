# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Each frontier contains only versions already authorized by both the
    # host directory and the graph. Never use a hidden version as a bridge.
    class SourceTraversal
      def initialize(session, host, scope, max_depth:, max_versions:)
        unless max_depth.is_a?(Integer) && (0..8).cover?(max_depth) &&
               max_versions.is_a?(Integer) && (1..250).cover?(max_versions)
          raise ArgumentError, "expected depth 0..8 and version limit 1..250"
        end

        @session = session
        @host = host
        @scope = scope
        @context = scope.fetch(:context)
        @max_depth = max_depth
        @max_versions = max_versions
      end

      def versions_for(source)
        @context.graph.check_ref!(source, :node)
        versions = {}
        query = @context.match.node(:source, ref: source).in(:VERSION_OF, :item, :MaterialVersion)
                        .return(:item).order(item: :version_id)
        pages(query) do |rows|
          materials = visible(rows)
          rows.each do |row|
            node = row.fetch(:item)
            item = materials[node[:version_id]]
            next unless item && item.ref == node.ref && item.source == source

            versions[item.id] = item
            check_size!(versions)
          end
        end
        versions.values.freeze
      end

      def trace(roots, direction:)
        versions = roots.to_h { |version| [version.id, version] }
        check_size!(versions)
        links = Set.new
        frontier = versions.keys
        depth = 0
        until frontier.empty?
          following = []
          neighbors(frontier, versions, direction) do |material, link|
            links << link
            raise TraversalLimit, "too many dependencies" if links.size > 1_000
            next if versions.key?(material.id)
            raise TraversalLimit, "source depth exceeded" if depth == @max_depth

            versions[material.id] = material
            check_size!(versions)
            following << material.id
          end
          frontier = following
          depth += 1
        end
        profiles = @host.provenance.profiles(versions, **@scope)
        SourceTrace.new(versions.freeze, links.to_a.freeze, profiles)
      end

      private

      def check_size!(versions)
        raise TraversalLimit, "too many material versions" if versions.size > @max_versions
      end

      def neighbors(frontier, versions, direction)
        root = @context.match.node(:start, :MaterialVersion, version_id: frontier)
        SourceProvenance::RELATIONS.each do |relation, type|
          query = root.public_send(direction, type, :item, :MaterialVersion, edge: :link)
                      .return(:start, :item, :link).order(start: :version_id, item: :version_id)
          pages(query) do |rows|
            permitted = allowed(rows)
            next if permitted.empty?

            materials = visible(permitted)
            permitted.each do |row|
              item = row.fetch(:item)
              material = materials[item[:version_id]]
              next unless material && material.ref == item.ref

              start = row.fetch(:start)
              next unless versions.fetch(start[:version_id]).ref == start.ref

              from, to = start[:version_id], material.id
              from, to = to, from if direction == :in
              yield material, SourceDependency.new(-from, relation, -to)
            end
          end
        end
      end

      def visible(rows)
        @session.materials(rows.map { |row| row.fetch(:item)[:version_id] }.uniq)
      end

      def allowed(rows)
        refs = rows.map { |row| row.fetch(:link).ref }.uniq.freeze
        grants = @host.permissions.allowed_ids(**@scope, kind: :dependencies, ids: refs)
        raise AccessDenied unless grants.is_a?(Array) && (grants - refs).empty?

        allowed = grants.to_set
        rows.select { |row| allowed.include?(row.fetch(:link).ref) }
      end

      # Apply the result budget after host grants. A hidden row at a page
      # boundary must neither displace a visible result nor cause overflow.
      def pages(query)
        size = [128, Pglpg.configuration.max_rows].min
        offset = 0
        loop do
          rows = query.limit(size).offset(offset).to_a
          break if rows.empty?

          yield rows
          break if rows.size < size

          offset += size
        end
      end
    end
    private_constant :SourceTraversal
  end
end
