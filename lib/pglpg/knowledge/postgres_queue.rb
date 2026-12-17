# frozen_string_literal: true

require "digest/sha2"
require "json"

module Pglpg
  module Knowledge
    # The host supplies an exact, versioned authorization boundary. Entries
    # cache eligibility and filter keys only. Detail always uses live records.
    class PostgresQueue
      KEY = %i[audience question_id].freeze

      def self.create_table!(connection, table:, questions:)
        name = table.to_s
        raise ArgumentError, "expected a short table name" unless /\A[a-z][a-z0-9_]{0,39}\z/.match?(name)

        connection.transaction(requires_new: true) do
          connection.create_table(table, id: false) do |t|
            t.text :audience, null: false
            t.uuid :question_id, null: false
            t.bigint :revision, null: false
            t.bigint :subject_id
            t.text :property_id, :search_text
            t.text :project_keys, array: true
            t.boolean :pending, :conflicting
            t.foreign_key questions, column: :question_id, on_delete: :cascade
            t.index KEY, unique: true, include: :revision, name: "#{name}_version"
            t.index :question_id
            t.index %i[audience pending question_id], where: "pending IS NOT NULL", name: "#{name}_page"
            t.index %i[audience subject_id question_id], name: "#{name}_subject"
            t.index %i[audience question_id], where: "conflicting", name: "#{name}_conflict"
          end
          connection.add_index(questions, %i[identity_domain id], include: :lock_version, name: "#{name}_domain")
        end
      end

      def initialize(entries:, audience:)
        raise ConfigurationError, "supply an audience revision callback" unless audience.respond_to?(:call)

        @entries = entries
        @audience = audience
        freeze
      end

      def fetch(selection, match, operation, context:, domain:, project:, &load)
        db = context.graph.connection
        raise AdapterError, "expected the graph transaction" unless db.transaction_open? && @entries.lease_connection.equal?(db)

        scope = @audience.call(context:, project:)
        raise AccessDenied unless scope.is_a?(String) && !scope.strip.empty?

        boundary = [1, context.graph.name, domain, project.to_s, scope]
        boundary << context.as_of.to_s if context.as_of
        key = Digest::SHA256.hexdigest(JSON.generate(boundary))
        entries = @entries.where(audience: key)
        missing = outdated(selection, entries)
        return refresh(missing, key, match, &load) if operation == :refresh

        # An unprimed audience uses the independent, fully authorized reader.
        return unless entries.exists?

        dirty = missing.pluck(:id)
        fresh = match.restrict(entries)
        fresh = fresh.where.not(question_id: dirty) if dirty.any?
        changed = dirty.each_slice(50).flat_map { |ids| load.call(selection.where(id: ids).to_a) }
        changed.select! { |item| match.match?(item) }

        case operation
        when :count then fresh.count + changed.size
        when :summary then summary(fresh, changed, match)
        when :ids then page(fresh, changed, match).map { |id| QuestionId.new(id) }
        when :list
          ids = page(fresh, changed, match)
          return [] if ids.empty?

          items = load.call(selection.where(id: ids).to_a).index_by { |item| item.id.value }
          ids.map do |id|
            item = items[id]
            raise AdapterError, "refresh the queue authorization scope" unless item && match.match?(item)

            item
          end
        end
      end

      private

      # The same lock version changes on membership, citation and decision
      # writes. Include new questions and both ends of a redirect.
      def outdated(selection, entries)
        q = selection.klass.arel_table
        e = @entries.arel_table
        current = entries.where(e[:question_id].eq(q[:id]).and(e[:revision].eq(q[:lock_version])))
        selection.where(current.arel.exists.not)
      end

      def refresh(missing, key, match)
        missing.find_in_batches(batch_size: 50) do |rows|
          items = yield(rows).index_by { |item| item.id.value }
          attributes = rows.map do |row|
            item = items[row.id]
            flags = item ? match.attributes(item) : {}
            { audience: key, question_id: row.id, revision: row.lock_version, pending: nil, conflicting: nil,
              search_text: nil, project_keys: nil, property_id: nil, subject_id: nil }.merge(flags)
          end
          @entries.upsert_all(attributes, unique_by: KEY)
        end
        true
      end

      def summary(entries, changed, match)
        tallies = entries.group(:pending, :conflicting).count
        extra = match.summary(changed)
        QueueSummary.new(extra.total + tallies.values.sum,
                         extra.pending + tallies.sum { |(pending, _), count| pending ? count : 0 },
                         extra.conflicting + tallies.sum { |(_, conflict), count| conflict ? count : 0 })
      end

      def page(entries, changed, match)
        # At most changed.size earlier rows can displace a clean page.
        skip = [0, match.offset - changed.size].max
        shift = match.offset - skip
        ids = entries.order(question_id: match.order).offset(skip).limit(match.per + shift).pluck(:question_id)
        return ids if changed.empty?

        ids.concat(changed.map { |item| item.id.value }).sort!
        ids.reverse! if match.order == :desc
        ids.drop(shift).take(match.per)
      end
    end
  end
end
