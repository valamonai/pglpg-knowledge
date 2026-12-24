# frozen_string_literal: true

module Pglpg
  module Knowledge
    # Keep stable identities separate from the rebuildable, current membership.
    class PostgresQuestions
      KEY = %i[identity_domain subject_id property_id scope_version scope_digest].freeze

      def self.create_tables!(connection, questions:, memberships:, contributions:, assertions:, nodes_table:)
        names = [questions, memberships, contributions].map(&:to_s)
        unless names.uniq.size == 3 && names.all? { |name| /\A[a-z][a-z0-9_]{0,39}\z/.match?(name) }
          raise ArgumentError, "expected three short, unqualified table names"
        end

        connection.transaction(requires_new: true) do
          connection.create_table(questions, id: :uuid) do |t|
            t.text :identity_domain, :property_id, :scope_digest, :scope_canonical, null: false
            t.integer :scope_version, null: false
            t.bigint :subject_id, null: false
            t.bigint :lock_version, default: 0, null: false
            t.uuid :latest_resolution_id, :effective_acceptance_id
            t.index KEY, unique: true, name: "#{questions}_identity"
            t.foreign_key nodes_table, column: :subject_id
          end
          connection.create_table(memberships) do |t|
            t.uuid :question_id, null: false
            t.bigint :claim_id, null: false
            t.index %i[question_id claim_id], unique: true
            t.index :claim_id
            t.foreign_key questions, column: :question_id
            t.foreign_key nodes_table, column: :claim_id
          end
          connection.create_table(contributions, id: false) do |t|
            t.bigint :assertion_id, primary_key: true
            t.bigint :membership_id
            t.index :membership_id
            t.foreign_key assertions, column: :assertion_id
            t.foreign_key memberships, column: :membership_id
          end
        end
      end

      def initialize(questions:, memberships:, contributions:, current:, provenance:, resolution: nil, queue: nil, facets: nil,
                     review_inputs: nil, on_review_row: nil, insert_bound_contributions: false)
        @review_inputs = review_inputs
        @on_review_row = on_review_row
        @questions = questions
        @memberships = memberships
        @contributions = contributions
        @insert_bound_contributions = insert_bound_contributions
        @current = current
        @provenance = provenance
        raise ConfigurationError, "expected PostgresQueue" unless queue.nil? || queue.is_a?(PostgresQueue)

        @queue = queue
        @facets = facets
        @resolution = resolution
        freeze
      end

      # Serialize replays of the same assertion before resolving its current
      # revision and subject. Only affected questions are locked, in UUID order.
      def sync(assertion, context:, project:, domain:, newly_recorded: false, &resolve)
        raise AdapterError, "expected a transaction" unless connection(context).transaction_open?

        if newly_recorded && @insert_bound_contributions && !@contributions.current_scope && !@contributions.default_scopes?
          return sync_new(assertion, context:, project:, domain:, &resolve)
        end

        id = assertion.assertion_id.value.to_i
        # A newly inserted row is already locked until this transaction ends.
        link, = PostgresInsert.call(@contributions, { assertion_id: id }, unique_by: :assertion_id)
        link = @contributions.lock.find_by!(assertion_id: id) unless link&.assertion_id == id
        old = @memberships.find(link.membership_id) if link.membership_id
        if current?(assertion, context:, project:)
          claim, key = yield
          target, inserted = identify(domain, claim.statement, key, lock: old.nil?) if key
        end
        return false if old.nil? && !target
        return false if target && old&.question_id == target.id && old.claim_id == claim.ref.id

        ids = [old&.question_id, target&.id].compact.uniq
        affected = @questions.where(id: ids)
        # With no old membership, identify locks the sole affected question.
        # A moved member still locks both questions in a consistent order.
        if old
          lock_ids = inserted ? ids - [target.id] : ids
          @questions.where(id: lock_ids).order(:id).lock.load
        end
        member = membership_for(target, claim, inserted:) if target
        link.update!(membership_id: member&.id)
        old.delete if old && !@contributions.exists?(membership_id: old.id)
        affected.update_all("lock_version = lock_version + 1")
        true
      end

      # A single impact lookup can touch many questions through one source.
      # Keep these verified inputs local to the caller's read transaction.
      ReviewBatch = Data.define(:questions, :rows, :sources)
      private_constant :ReviewBatch

      def review_batch(ids, context:, project:, domain:, registry:, assertions:)
        raise AdapterError, "expected a transaction" unless connection(context).transaction_open?

        rows = @questions.where(id: ids, identity_domain: domain).to_a
        review_rows(rows, context:, project:, domain:, registry:, assertions:)
      end

      # Share only the undecorated question and its authorized sources. A
      # decision, token or citation must always come from the current read.
      # The host provides a fresh version of every eligibility dependency.
      class ReviewInputs
        Entry = Data.define(:key, :stamp, :questions, :sources)
        private_constant :Entry

        def initialize(checkpoint: nil, &version)
          raise ArgumentError unless checkpoint.nil? || checkpoint.is_a?(Entry)

          @entry = checkpoint
          @version = version
        end

        # A short-lived in-process handoff between a verified draft and
        # submission. Retain no row, session, policy callback or review token.
        # The next reader still needs an exact key and live eligibility stamp.
        def checkpoint(limit:)
          entry = @entry
          return unless entry && entry.sources.size <= limit

          # Rails zoned timestamps can retain mutable time zone internals.
          # Preserve the instant with an independent frozen UTC value.
          pins = entry.sources.transform_values do |item|
            next item if Ractor.shareable?(item) || !item.is_a?(Assertion)

            times = item.to_h.slice(:created_at, :observed_at, :event_at, :observed_through)
            item.with(**times.transform_values { |time| time&.to_time&.getutc&.freeze })
          end
          questions, sources, stamp = Ractor.make_shareable([entry.questions, pins, entry.stamp], copy: true)
          Entry.new(entry.key.freeze, stamp, questions, sources)
        rescue Ractor::Error, TypeError
          nil
        end

        def fetch(row, context:, project:, domain:, registry:)
          key = [context.graph, context.viewer, context.as_of, project, domain, registry, row.id, row.subject_id, row.property_id,
                 row.scope_version, row.scope_digest, row.scope_canonical]
          before = @version.call(row)
          entry = @entry
          if before && entry&.key == key && entry.stamp == before
            return ReviewBatch.new(entry.questions, { row.id => row }, entry.sources)
          end

          @entry = nil
          batch = yield
          if before && batch.questions.size == 1 && before == @version.call(row)
            @entry = Entry.new(key, before, batch.questions.freeze, batch.sources.freeze)
          end
          batch
        end
      end

      def review_rows(rows, context:, project:, domain:, registry:, assertions:)
        if @review_inputs && rows.one?
          return @review_inputs.fetch(rows.first, context:, project:, domain:, registry:) do
            build_review_rows(rows, context:, project:, domain:, registry:, assertions:)
          end
        end

        build_review_rows(rows, context:, project:, domain:, registry:, assertions:)
      end

      def build_review_rows(rows, context:, project:, domain:, registry:, assertions:)
        review = QuestionReview.new(registry, domain, @provenance, nil, context:, project:)
        sources = {}
        items = eligible(rows, assertions, review, context:, project:) do |assertion|
          sources[assertion.assertion_id] = assertion
        end
        ReviewBatch.new(items.index_by { |item| item.id.value }, rows.index_by(&:id), sources)
      end

      private :build_review_rows

      def each_review_row(context:, domain:, &block)
        raise AdapterError, "expected a transaction" unless connection(context).transaction_open?

        @questions.where(identity_domain: domain).find_in_batches(batch_size: 50, order: :desc, &block)
      end

      # A retired report can leave a stable question with no current members.
      # History starts from the identity index and verifies pinned inputs.
      def view_rows(context:, domain:, subject:, property:, question_id:, &block)
        raise AdapterError, "expected a transaction" unless connection(context).transaction_open?

        rows = @questions.where(identity_domain: domain)
        if question_id
          return unless /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/.match?(question_id.value)

          rows = rows.where(id: question_id.value)
        else
          rows = rows.where(subject_id: subject.id, property_id: property.to_s)
        end
        rows.find_in_batches(batch_size: 50, &block)
      end

      # Keep the caller's order, then the UUID order of single-subject views.
      # A subject may have many qualifier scopes. Never load every scope at once.
      def fact_rows(context:, domain:, subject_ids:, property:, question_ids:, size:)
        raise AdapterError, "expected a transaction" unless connection(context).transaction_open?

        rows = @questions.where(identity_domain: domain)
        if subject_ids
          rows = rows.where(property_id: property.to_s).in_order_of(:subject_id, subject_ids).order(:id)
        else
          rows = rows.in_order_of(:id, question_ids)
        end
        offset = 0
        loop do
          page = rows.limit(size).offset(offset).to_a
          yield page unless page.empty?
          break if page.size < size

          offset += page.size
        end
      end

      def recorded_question(row, pairs, context:, project:, domain:, registry:)
        review = QuestionReview.new(registry, domain, @provenance, nil, context:, project:)
        question = review.build([row], { row.id => pairs.values }).first
        question if question && question.candidates.sum { |candidate| candidate.observation_ids.size } == pairs.size
      end

      # Membership alone cannot distinguish retirement from lost visibility.
      def revision_statuses(assertions, context:, project:)
        assertions.to_h do |assertion|
          [assertion.assertion_id, current?(assertion, context:, project:) ? :current : :retired]
        end
      end

      def review_row(id, context:, domain:, lock: false, history_store: nil)
        raise AdapterError, "expected a transaction" unless connection(context).transaction_open?
        raise ArgumentError, "expected a QuestionId" unless id.is_a?(QuestionId)

        row = @questions.where(id: id.value, identity_domain: domain)
        row = with_history_presence(row, history_store) if history_store
        result = (lock ? row.lock : row).first
        if result && result.id == id.value
          @on_review_row&.call(result) if history_store
          result
        end
      end

      def review_row_for(statement, key, context:, domain:, history_store: nil)
        raise AdapterError, "expected a transaction" unless connection(context).transaction_open?
        return unless key

        row = @questions.where(identity_domain: domain, subject_id: statement.subject.id,
                               property_id: statement.property.to_s, scope_version: key.version,
                               scope_digest: key.digest, scope_canonical: key.canonical)
        row = with_history_presence(row, history_store) if history_store
        result = row.first
        @on_review_row&.call(result) if history_store && result
        result
      end

      def with_history_presence(scope, store)
        table = @questions.arel_table
        scope = scope.select(table[Arel.star]) if scope.select_values.empty?
        scope.select(store.history_exists(table[:id]).as("knowledge_has_history"))
      end
      private :with_history_presence

      def with_evidence_lock(id, context:, domain:)
        raise AdapterError, "expected a transaction" unless connection(context).transaction_open?

        row = @questions.where(id: id.value, identity_domain: domain)
        raise AccessDenied unless row.lock.first&.id == id.value

        yield -> { row.update_all("lock_version = lock_version + 1") }
      end

      def with_assertion_evidence_lock(id, context:, domain:)
        raise AdapterError, "expected a transaction" unless connection(context).transaction_open?

        link = @contributions.lock.find_by(assertion_id: id.value.to_i)
        return yield unless link&.membership_id

        membership = @memberships.find(link.membership_id)
        with_evidence_lock(QuestionId.new(membership.question_id), context:, domain:) do |touch|
          result = yield
          touch.call
          result
        end
      end

      def fetch(operation:, filters:, context:, project:, domain:, registry:, assertions:, citations: nil,
                resolutions: nil, host_snapshot: true)
        # Active Record may normalize malformed or differently formatted UUIDs.
        if filters[:id] && !/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/.match?(filters[:id].value)
          return nil
        end

        db = connection(context)
        options = db.transaction_open? ? {} : { isolation: :repeatable_read }
        db.transaction(**options) do
          selection = @questions.where(identity_domain: domain)
          selection = selection.where(subject_id: filters[:subject].id) if filters[:subject]
          selection = selection.where(id: filters[:id].value) if filters[:id]
          selection = selection.where(property_id: filters[:property].to_s) if filters[:property]
          review = QuestionReview.new(registry, domain, @provenance, host_snapshot ? @resolution : nil, context:, project:)
          match = QuestionSelection.new(filters, @facets, context:, project:)
          load = lambda do |rows|
            items = eligible(rows, assertions, review, context:, project:)
            resolutions ? resolutions.decorate(items, rows) : items
          end
          raise ConfigurationError, "configure a queue index" if operation == :refresh && !@queue

          if @queue && operation != :find
            raise AccessDenied unless block_given?

            yield
            result = @queue.fetch(selection, match, operation, context:, domain:, project:, &load)
          end
          result ||= scan(selection, match, operation, &load)
          if citations && operation == :list
            citations.with_counts(result)
          elsif citations && operation == :find && result
            citations.with_counts([result]).first
          else
            result
          end
        end
      end

      private

      def scan(selection, match, operation, &load)
        rows = selection.find_in_batches(batch_size: 50, order: match.order)
        visible = rows.lazy.flat_map(&load).select { |item| match.match?(item) }
        case operation
        when :find then visible.first
        when :count then visible.count
        when :summary then match.summary(visible)
        when :ids then visible.drop(match.offset).take(match.per).map(&:id).to_a
        when :list then visible.drop(match.offset).take(match.per).to_a
        end
      end

      def connection(context)
        db = context.graph.connection
        unless [@questions, @memberships, @contributions].all? { |model| model.lease_connection.equal?(db) }
          raise AdapterError, "question models must use the graph connection"
        end
        db
      end

      def current?(assertion, **scope)
        case @current.call(assertion:, **scope)
        when true then true
        when false then false
        else raise AdapterError, "expected a revision status"
        end
      end

      # New assertions and their contributions commit in the same transaction.
      # Hosts may opt in when a contribution can be inserted with its binding
      # directly, without an intermediate null membership or update callback.
      def sync_new(assertion, context:, project:, domain:)
        if current?(assertion, context:, project:)
          claim, key = yield
          target, inserted = identify(domain, claim.statement, key, lock: true) if key
          member = membership_for(target, claim, inserted:) if target
        end

        id = assertion.assertion_id.value.to_i
        row, = PostgresInsert.call(@contributions, { assertion_id: id, membership_id: member&.id }, unique_by: :assertion_id)
        raise AccessDenied unless row&.assertion_id == id && row.membership_id == member&.id
        return false unless target

        @questions.where(id: target.id).update_all("lock_version = lock_version + 1")
        true
      end

      def membership_for(target, claim, inserted:)
        attrs = { question_id: target.id, claim_id: claim.ref.id }
        inserted ? @memberships.create!(attrs) : @memberships.find_or_create_by!(attrs)
      end

      def identify(domain, statement, key, lock:)
        identity = { identity_domain: domain, subject_id: statement.subject.id, property_id: statement.property.to_s,
                     scope_version: key.version, scope_digest: key.digest }
        row, inserted = PostgresInsert.call(@questions, identity.merge(scope_canonical: key.canonical), unique_by: KEY)
        unless row && identity.all? { |column, value| row.public_send(column) == value }
          lookup = lock ? @questions.lock : @questions
          row = @questions.uncached { lookup.find_by!(identity) }
          inserted = false
        end
        raise AccessDenied unless row.scope_canonical == key.canonical

        [row, inserted]
      end

      def eligible(rows, assertions, review, **scope)
        return [] if rows.empty?

        contributions = @contributions.arel_table
        membership_rows = @memberships.where(question_id: rows.map(&:id)).select(:id, :question_id, :claim_id)
        # Use the model's attribute types when plucking from the scoped subquery.
        members = @memberships.arel_table.alias("eligible_memberships")
        join = contributions.join(membership_rows.arel.as(members.name))
                            .on(contributions[:membership_id].eq(members[:id])).join_sources
        links = @contributions.joins(join).order(contributions[:assertion_id])
                              .pluck(contributions[:assertion_id], members[:question_id], members[:claim_id])
        by_id = links.to_h { |id, question_id, claim_id| [AssertionId.new(id), [question_id, claim_id]] }
        groups = Hash.new { |h, k| h[k] = [] }
        assertions.each_reviewable(by_id.keys) do |assertion, claim|
          question_id, claim_id = by_id.fetch(assertion.assertion_id)
          next unless claim_id == claim.ref.id && current?(assertion, **scope)

          yield assertion if block_given?
          groups[question_id] << [assertion, claim]
        end
        review.build(rows, groups)
      end
    end
  end
end
