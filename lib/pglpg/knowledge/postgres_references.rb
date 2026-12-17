# frozen_string_literal: true

module Pglpg
  module Knowledge
    # One immutable binding per material version. Passages are reusable within
    # a project. Only opaque keys and graph relationships leave these tables.
    class PostgresReferences
      KEY = %i[identity_domain project_key version_id selector_digest].freeze

      def self.declare_on(dsl, source: :Source)
        dsl.node :MaterialVersion do
          property :version_id, :string, required: true
          key :version_id
        end
        dsl.node :Reference do
          property :reference_id, :string, required: true
          key :reference_id
        end
        dsl.edge :VERSION_OF, from: :MaterialVersion, to: source
        dsl.edge :LOCATES, from: :Reference, to: :MaterialVersion
      end

      def self.create_tables!(connection, pins:, references:, nodes_table:)
        names = [pins.to_s, references.to_s]
        unless names.uniq.size == 2 && names.all? { |n| /\A[a-z][a-z0-9_]{0,39}\z/.match?(n) }
          raise ArgumentError, "expected two short, unqualified table names"
        end

        connection.transaction(requires_new: true) do
          connection.create_table(pins, id: false) do |t|
            t.text :version_id, primary_key: true
            t.bigint :material_node_id, :source_node_id, null: false
            t.text :fingerprint, null: false
            t.index :material_node_id, unique: true
            t.foreign_key nodes_table, column: :material_node_id
            t.foreign_key nodes_table, column: :source_node_id
          end
          connection.create_table(references, id: :uuid) do |t|
            t.text :identity_domain, :project_key, :version_id, null: false
            t.text :selector_digest, :selector_json, null: false
            t.index KEY, unique: true, name: "#{references}_passage"
            t.index :version_id
            t.foreign_key pins, column: :version_id, primary_key: :version_id
          end
          names.each { |name| ImmutableTable.protect!(connection, name) }
        end
      end

      def initialize(pins:, references:, &attributes)
        @pins = pins
        @references = references
        @attributes = attributes
        freeze
      end

      def transaction(context, write: false, &block)
        db = context.graph.connection
        unless [@pins, @references].all? { |model| model.lease_connection.equal?(db) }
          raise AdapterError, "reference models must use the graph connection"
        end
        if write
          raise AdapterError, "expected a host transaction" unless db.transaction_open?

          return db.transaction(requires_new: true, &block) || raise(AdapterError, "reference write rolled back")
        end

        db.transaction(**(db.transaction_open? ? {} : { isolation: :repeatable_read }), &block)
      end

      def visible(context, materials)
        stored = @pins.where(version_id: materials.keys).index_by(&:version_id)
        paths = paths_by_key(context, :MaterialVersion, :version_id, materials.keys, :VERSION_OF)
        materials.select do |id, item|
          next false unless item.is_a?(MaterialVersion) && item.id == id && paths[id] == [item.ref, item.source]

          !stored.key?(id) || matches?(stored.fetch(id), item)
        end
      end

      def append(material, selector, **partition)
        @pins.insert_all([{ version_id: material.id, material_node_id: material.ref.id,
                            source_node_id: material.source.id, fingerprint: material.fingerprint }])
        saved = @pins.uncached { @pins.find_by(version_id: material.id) }
        raise AccessDenied unless saved && matches?(saved, material)

        data = selector.canonical
        key = partition.merge(version_id: material.id, selector_digest: Digest::SHA256.hexdigest(data))
        result = @references.insert_all([key.merge(selector_json: data)], unique_by: KEY, returning: %w[id])
        row = @references.uncached { @references.find_by(key) }
        raise AccessDenied unless row && row.selector_json == data

        [ReferenceId.new(row.id), result.rows.any?]
      end

      def project(id, material, context:, project:)
        attrs = @attributes ? @attributes.call(context:, project:, material:) : {}
        writer = context.trusted_writer
        node = writer.insert_node(:Reference, properties: { reference_id: id.value }, attrs: attrs.fetch(:node, {}))
        writer.insert_edge(:LOCATES, from: node, to: material.ref, attrs: attrs.fetch(:edge, {}))
      end

      def version_id(id, **partition)
        return unless /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/.match?(id.value)

        @references.where(**partition, id: id.value).pick(:version_id)
      end

      def ids(material, **partition)
        @references.where(**partition, version_id: material.id).order(:id).ids.map { |id| ReferenceId.new(id) }
      end

      def read(context, material, ids, **partition)
        paths = paths_by_key(context, :Reference, :reference_id, ids.map(&:value), :LOCATES)
        paths.select! { |_, (_, target)| target == material.ref }
        @references.where(**partition, version_id: material.id, id: paths.keys).order(:id).filter_map do |row|
          next unless Digest::SHA256.hexdigest(row.selector_json) == row.selector_digest

          Reference.new(ReferenceId.new(row.id), paths.fetch(row.id).first, material, Selector.load(row.selector_json))
        end
      end

      private

      def matches?(pin, item)
        pin.material_node_id == item.ref.id && pin.source_node_id == item.source.id && pin.fingerprint == item.fingerprint
      end

      def paths_by_key(context, type, key, ids, edge)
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
  end
end
