# frozen_string_literal: true

module Pglpg
  module Knowledge
    module GraphPaths
      private

      def paths_by_key(context, type, key, ids, edge)
        return PrivatePaths.targets(context, type, key, ids, [edge]).first if PrivatePaths.enabled?(context)

        paths = {}
        # A result limit must never turn ambiguous endpoints into a single match.
        ids.each_slice([500, Pglpg.configuration.max_rows].min) do |batch|
          rows = context.match.node(:item, type, **{ key => batch }).out(edge, :target).return(:item, :target).to_a
          rows.each do |row|
            id = row.fetch(:item)[key]
            paths[id] = paths.key?(id) ? nil : [row.fetch(:item).ref, row.fetch(:target).ref]
          end
        end
        paths
      end
    end
    private_constant :GraphPaths
  end
end
