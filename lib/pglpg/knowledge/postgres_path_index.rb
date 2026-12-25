# frozen_string_literal: true

require_relative "postgres_packed_path_scan"

module Pglpg
  module Knowledge
    # A covering index for single-contribution paths. Never stores queue order,
    # audience, grants or drafts. Incomplete paths always require native reads.
    # The revision MUST cover every indexed input, including external storage.
    class PostgresPathIndex
      def initialize(table:, revision:, contributions:, memberships:, supplement: nil, packed_work_mem_kib: nil)
        raise ArgumentError unless /\A[a-z][a-z0-9_]{0,40}\z/.match?(table.to_s) && revision.respond_to?(:call)

        unless packed_work_mem_kib.nil? || (packed_work_mem_kib.is_a?(Integer) && packed_work_mem_kib.between?(64, 2**31 - 1))
          raise ArgumentError, "expected PostgreSQL work memory in KiB"
        end

        @packed_work_mem_kib = packed_work_mem_kib
        @supplement = supplement
        @paths = %(public."#{table}")
        @stamp = %(public."#{table}_stamp")
        @invalidate = %(public."#{table}_invalidate")
        @revision = revision
        @contributions, @memberships = contributions, memberships
      end

      def install(db)
        db.execute(<<~SQL)
          CREATE TABLE #{@paths} (
            question_id uuid PRIMARY KEY, assertion_id bigint, subject_uid text,
            source_revision text, policy_value integer, acceptance_id uuid, version_id text
          );
          CREATE TABLE #{@stamp} (singleton boolean PRIMARY KEY CHECK (singleton), token text NOT NULL, entries bigint NOT NULL);
          CREATE FUNCTION #{@invalidate}() RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog AS $$
          BEGIN
            DELETE FROM #{@stamp};
            RETURN NULL;
          END
          $$;
          CREATE TRIGGER invalidate_stamp AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON #{@paths}
            FOR EACH STATEMENT EXECUTE FUNCTION #{@invalidate}();
        SQL
      end

      def build_token(db)
        check(db)
        token = @revision.call
        raise StaleReview unless token.is_a?(String) && !token.empty?

        token.dup.freeze
      end

      # Invoked within the scanning transaction. Persist no negative proofs.
      def replace(db, sql, token: build_token(db))
        check(db)
        raise StaleReview unless token == build_token(db)

        db.execute("LOCK TABLE #{@stamp} IN EXCLUSIVE MODE")
        db.execute("DELETE FROM #{@stamp}; DELETE FROM #{@paths}")
        entries = db.update(<<~SQL)
          INSERT INTO #{@paths}
          WITH single AS (
            SELECT m.question_id, min(c.assertion_id) AS assertion_id
            FROM #{@memberships.quoted_table_name} m
            JOIN #{@contributions.quoted_table_name} c ON c.membership_id = m.id
            GROUP BY m.question_id HAVING count(*) = 1
          )
          SELECT w.id, s.assertion_id, w.subject_uid, w.source_revision, w.policy_value,
                 w.acceptance_id, CASE WHEN s.assertion_id IS NOT NULL THEN w.accepted_version END
          FROM (#{sql}) w LEFT JOIN single s ON s.question_id = w.id AND s.assertion_id = w.assertion_id
            AND w.policy_value IS NOT NULL AND (w.supported OR w.accepted_version IS NOT NULL)
          ORDER BY w.id DESC
        SQL
        yield if block_given? # restore planner settings before native lookups
        supplement(db) if @supplement
        raise StaleReview unless token == @revision.call

        db.execute("INSERT INTO #{@stamp} VALUES (true, #{db.quote(token)}, #{entries})")
        entries
      end

      # Return only authorized paths, plus unresolved IDs for full evaluation.
      # The three scopes must return unique revision, uid and version_id values.
      # policy_value is a host-provided monotone visibility requirement.
      def scan(db, sources:, subjects:, versions:, clearance:, limit:)
        token = scan_token(db, sources:, subjects:, versions:, clearance:, limit:)
        return unless token

        rows = db.select_rows(<<~SQL)
          WITH src AS MATERIALIZED (#{sources.to_sql}), sub AS MATERIALIZED (#{subjects.to_sql}),
            ver AS MATERIALIZED (#{versions.to_sql})
          SELECT p.question_id, (p.assertion_id IS NOT NULL AND p.acceptance_id IS NULL), v.version_id
          FROM #{@paths} p
          LEFT JOIN src s ON p.source_revision = s.revision
          LEFT JOIN sub i ON p.subject_uid = i.uid
          LEFT JOIN ver v ON p.version_id = v.version_id
          WHERE p.assertion_id IS NULL OR p.policy_value IS NULL
             OR (s.revision IS NOT NULL AND i.uid IS NOT NULL AND p.policy_value <= #{clearance})
          ORDER BY p.question_id DESC
        SQL
        rows if token == @revision.call
      end

      # Resolve exceptions live and construct the two immutable checkpoint
      # objects without transferring a Ruby row per proved question.
      def packed_scan(db, sources:, subjects:, versions:, clearance:, limit:, audience:, revision:, drafts:, &resolve)
        raise ArgumentError unless resolve && audience.is_a?(String) && !audience.empty?
        raise ArgumentError unless drafts.is_a?(Array) && drafts.all? { |id| id.is_a?(String) && PackedUUIDs::PATTERN.match?(id) }

        token = scan_token(db, sources:, subjects:, versions:, clearance:, limit:)
        return unless token && revision == token && drafts.size <= limit

        packed = PostgresPackedPathScan.new(db, paths: @paths, sources:, subjects:, versions:, clearance:, drafts:)
        uncertain = with_packed_work_mem(db) { packed.uncertain_ids(limit) }.each(&:freeze).freeze
        return if uncertain.size > limit

        resolved = resolve.call(uncertain)
        checkpoint = with_packed_work_mem(db) do
          packed.checkpoint(resolved, uncertain:, audience:, revision: token, limit:)
        end
        checkpoint if token == @revision.call
      end

      private

      # A trusted resolver may certify additional single-input acceptances
      # with native reads. Bind each returned witness to the unique actual
      # contribution and current resolution. Never turn an omission into proof.
      def supplement(db)
        cursor = nil
        loop do
          after = "AND question_id > #{db.quote(cursor)}" if cursor
          rows = db.select_rows(<<~SQL)
            SELECT question_id, acceptance_id FROM #{@paths}
            WHERE assertion_id IS NULL AND acceptance_id IS NOT NULL #{after}
            ORDER BY question_id LIMIT 100
          SQL
          break if rows.empty?

          cursor = rows.last.first
          candidates = rows.to_h.freeze
          additions = @supplement.call(candidates).map do |id, path|
            { id:, decision: candidates.fetch(id), assertion: Integer(path.fetch(:assertion_id)),
              subject: path.fetch(:subject_uid), source: path.fetch(:source_revision),
              threshold: Integer(path.fetch(:policy_value)), version: path.fetch(:version_id) }
          end
          next if additions.empty?

          db.execute(<<~SQL)
            UPDATE #{@paths} p SET assertion_id = w.assertion, subject_uid = w.subject,
              source_revision = w.source, policy_value = w.threshold, version_id = w.version
            FROM jsonb_to_recordset(#{db.quote(JSON.generate(additions))}::jsonb) AS
              w(id uuid, decision uuid, assertion bigint, subject text, source text, threshold integer, version text)
            WHERE p.question_id = w.id AND p.acceptance_id = w.decision AND p.assertion_id IS NULL
              AND w.version <> '' AND w.source <> '' AND w.subject <> ''
              AND (SELECT CASE WHEN count(*) = 1 THEN min(c.assertion_id) END
                   FROM #{@memberships.quoted_table_name} m
                   JOIN #{@contributions.quoted_table_name} c ON c.membership_id = m.id
                   WHERE m.question_id = p.question_id) = w.assertion
          SQL
        end
      end

      def with_packed_work_mem(db)
        return yield unless @packed_work_mem_kib

        db.transaction(requires_new: true) do
          previous = db.select_value("SHOW work_mem")
          db.execute(<<~SQL)
            SELECT set_config('work_mem',
              GREATEST(pg_size_bytes(current_setting('work_mem')) / 1024, #{@packed_work_mem_kib}) || 'kB', true)
          SQL
          result = yield
          db.execute("SELECT set_config('work_mem', #{db.quote(previous)}, true)")
          result
        end
      end

      def scan_token(db, sources:, subjects:, versions:, clearance:, limit:)
        check(db)
        raise ArgumentError unless clearance.is_a?(Integer) && limit.is_a?(Integer) && limit.positive?
        raise AdapterError unless [sources, subjects, versions].all? { |scope| scope.klass.lease_connection.equal?(db) }

        token = @revision.call
        return unless token.is_a?(String) && !token.empty?

        token = -token
        count = db.select_value("SELECT entries FROM #{@stamp} WHERE token = #{db.quote(token)}")
        token if count && count <= limit
      end

      def check(db)
        raise AdapterError unless [@contributions, @memberships].all? { |model| model.lease_connection.equal?(db) }
        raise AdapterError unless db.transaction_open? && %w[repeatable\ read serializable].include?(db.select_value("SHOW transaction_isolation"))
      end
    end
  end
end
