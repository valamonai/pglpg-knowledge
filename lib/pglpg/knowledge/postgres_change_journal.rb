# frozen_string_literal: true

require "json"

module Pglpg
  module Knowledge
    # Transactional change batches for callers that maintain a separate snapshot.
    # Install in a PostgreSQL transaction and call the append function with a
    # kind and text[] of affected keys from the same transaction as each write.
    # Use the reserved kind "invalidate" to require a full refresh. In
    # nonblocking mode, concurrent writers that cannot append without waiting
    # mark their own backend slot so their commit requires a full refresh.
    class PostgresChangeJournal
      IDENTIFIER = /\A[a-z][a-z0-9_]{0,39}\z/
      TOKEN = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/

      def initialize(name:, change_limit:, schema: "public", nonblocking: false)
        name = name.to_s
        schema = schema.to_s
        unless IDENTIFIER.match?(name) && IDENTIFIER.match?(schema)
          raise ArgumentError, "expected short PostgreSQL identifiers"
        end
        unless change_limit.is_a?(Integer) && change_limit.positive?
          raise ArgumentError, "expected a positive change limit"
        end

        @qualified_name = %("#{schema}".#{name})
        @observed_setting = "#{schema}.#{name}_observed_token"
        @change_limit = change_limit
        @nonblocking = nonblocking
      end

      def append_function = "#{@qualified_name}_append"

      def install(connection, retain: nil)
        validate_installation!(connection, retain)
        connection.execute(<<~SQL)
          CREATE TABLE #{cursor} (
            singleton boolean PRIMARY KEY DEFAULT TRUE CHECK (singleton),
            initial_token uuid NOT NULL DEFAULT gen_random_uuid(),
            position bigint NOT NULL DEFAULT 0
          );
          INSERT INTO #{cursor} DEFAULT VALUES;
          CREATE TABLE #{changes} (
            position bigint PRIMARY KEY,
            previous_token uuid NOT NULL UNIQUE,
            token uuid NOT NULL,
            writer xid8 NOT NULL,
            key_count integer NOT NULL,
            impacts jsonb NOT NULL
          );
          #{overflow_table_sql}
          CREATE VIEW #{generation} AS
          SELECT coalesce(changes.token, cursor.initial_token) AS token, cursor.position#{overflow_column_sql}
          FROM #{cursor} AS cursor
          LEFT JOIN #{changes} AS changes USING (position);
        SQL
        write_append_function(connection, retain:, replace: false)
      end

      # Update an existing journal in place without dropping its tables, view
      # or attached triggers. Supply the original configuration and retention.
      def refresh_append_function(connection, retain: nil)
        validate_installation!(connection, retain)
        write_append_function(connection, retain:, replace: true)
      end

      def revision(connection)
        # A subsequent write in this transaction must leave the observed batch intact.
        connection.uncached do
          connection.select_value(<<~SQL)
            SELECT set_config('#{observed_setting}', token::text, true)#{revision_suffix_sql} FROM #{generation}
          SQL
        end
      end

      # Returns distinct keys by kind, or nil when a full refresh is required.
      # Run alongside the caller's other reads in a consistent snapshot.
      def impacts(connection, from:, to:)
        return unless from.is_a?(String) && to.is_a?(String)

        from, from_overflow = from.split("/", 2) if @nonblocking
        to, to_overflow = to.split("/", 2) if @nonblocking
        return unless TOKEN.match?(from) && TOKEN.match?(to) && from_overflow == to_overflow

        events = connection.uncached do
          connection.select_rows(<<~SQL)
            SELECT change.position, change.impacts::text, latest.position
            FROM #{changes} AS change CROSS JOIN #{generation} AS latest
            WHERE change.position >= (SELECT position FROM #{changes} WHERE previous_token = #{connection.quote(from)})
              AND change.position <= latest.position AND latest.token = #{connection.quote(to)}
            #{overflow_condition_sql(connection, to_overflow)}
            ORDER BY change.position LIMIT #{@change_limit + 1}
          SQL
        end
        return if events.empty? || events.size > @change_limit

        next_position = events.first.first
        latest_position = events.last.last
        keys_by_kind = {}
        events.each do |position, event, _|
          return unless position == next_position

          next_position += 1
          impacts = JSON.parse(event)
          return if impacts.key?("invalidate")

          impacts.each { |kind, keys| (keys_by_kind[kind] ||= []).concat(keys) }
        end
        keys_by_kind.each_value(&:uniq!)
        keys_by_kind if next_position == latest_position + 1 && keys_by_kind.values.sum(&:size) <= @change_limit
      end

      private

      def validate_installation!(connection, retain)
        unless retain.nil? || (retain.is_a?(Integer) && retain.positive? && retain <= 2**63 - 1)
          raise ArgumentError, "expected a positive retention count"
        end
        raise ArgumentError, "expected an open transaction" unless connection.transaction_open?
      end

      # The head and tuple lookups always target at most one row. After an
      # empty-table vacuum, a cached scan can otherwise walk every aborted
      # version on each append. Keep planner preferences local to this function.
      def write_append_function(connection, retain:, replace:)
        connection.execute(<<~SQL)
          CREATE #{"OR REPLACE " if replace}FUNCTION #{append_function}(kind text, keys text[]) RETURNS void
          LANGUAGE plpgsql SET search_path = pg_catalog SET enable_seqscan = off SET jit = off AS $$
          DECLARE
            writer_id xid8 := pg_current_xact_id();
            last_change record;
            next_position bigint;
            previous_token uuid;
            batch_impacts jsonb;
            write_key_count integer := 0;
            #{"backend integer;" if @nonblocking}
          BEGIN
            IF kind IS NULL OR kind = '' THEN RAISE EXCEPTION 'expected a change kind'; END IF;
            IF kind <> 'invalidate' AND coalesce(cardinality(keys), 0) = 0 THEN RETURN; END IF;
            IF array_position(keys, NULL) IS NOT NULL THEN kind := 'invalidate'; END IF;
            #{overflow_write_sql}
            -- Subsequent writes can reuse the batch until a reader observes its token.
            -- Look up the head by primary key. The same writer holds the cursor
            -- lock until commit. Its visible tuple is valid for this call only.
            SELECT changes.ctid AS slot, changes.writer, changes.token, changes.impacts, changes.key_count
            INTO last_change FROM #{changes} AS changes
            WHERE changes.position = (SELECT position FROM #{cursor} WHERE singleton);
            IF last_change.writer = writer_id
              AND last_change.token::text IS DISTINCT FROM current_setting('#{observed_setting}', true) THEN
              IF last_change.impacts ? 'invalidate' OR (last_change.impacts -> kind) @> to_jsonb(keys) THEN
                -- A read inside a rolled-back savepoint can escape without its observed setting.
                UPDATE #{changes} SET token = gen_random_uuid() WHERE ctid = last_change.slot;
                IF NOT FOUND THEN RAISE EXCEPTION 'missing current journal batch'; END IF;
                RETURN;
              END IF;
              write_key_count := last_change.key_count - coalesce(jsonb_array_length(last_change.impacts -> kind), 0);
              keys := keys || ARRAY(SELECT jsonb_array_elements_text(last_change.impacts -> kind));
              batch_impacts := last_change.impacts;
            ELSE
              -- This row stays locked through commit, so batch positions follow commit order.
              -- A schema-only restore has no initial cursor. Allow concurrent
              -- first writers to bootstrap a single row without a read-side write.
              IF NOT FOUND THEN
                INSERT INTO #{cursor} DEFAULT VALUES ON CONFLICT DO NOTHING;
              END IF;
              UPDATE #{cursor} SET position = position + 1
              RETURNING position, initial_token INTO next_position, previous_token;
              SELECT coalesce(
                (SELECT token FROM #{changes} WHERE position = next_position - 1),
                previous_token
              ) INTO previous_token;
              batch_impacts := '{}'::jsonb;
            END IF;

            IF kind <> 'invalidate' THEN
              SELECT ARRAY(SELECT DISTINCT value FROM unnest(keys) AS value ORDER BY value
                LIMIT #{@change_limit + 1}) INTO keys;
              write_key_count := write_key_count + cardinality(keys);
            END IF;
            IF kind = 'invalidate' OR write_key_count > #{@change_limit} THEN
              batch_impacts := '{"invalidate":[]}'::jsonb;
              write_key_count := 0;
            ELSE
              batch_impacts := jsonb_set(batch_impacts, ARRAY[kind], to_jsonb(keys));
            END IF;

            IF next_position IS NOT NULL THEN
              INSERT INTO #{changes} (position, previous_token, token, writer, key_count, impacts)
              VALUES (next_position, previous_token, gen_random_uuid(), writer_id, write_key_count, batch_impacts);
              #{retention_sql(retain)}
            ELSE
              UPDATE #{changes} SET token = gen_random_uuid(), impacts = batch_impacts, key_count = write_key_count
              WHERE ctid = last_change.slot;
              IF NOT FOUND THEN RAISE EXCEPTION 'missing current journal batch'; END IF;
            END IF;
          END
          $$;
        SQL
      end

      def overflow_table_sql
        return unless @nonblocking

        "CREATE TABLE #{overflow} (slot integer PRIMARY KEY, token uuid NOT NULL);"
      end

      def overflow_column_sql
        return unless @nonblocking

        ", (SELECT string_agg(token::text, ',' ORDER BY slot) FROM #{overflow}) AS overflow"
      end

      def overflow_write_sql
        return unless @nonblocking

        <<~SQL
          -- Keep domain transactions out of lock cycles with the journal cursor.
          IF NOT pg_try_advisory_xact_lock(hashtextextended('#{observed_setting}', 0)) THEN
            SELECT id INTO STRICT backend FROM pg_stat_get_backend_idset() AS id
            WHERE pg_stat_get_backend_pid(id) = pg_backend_pid();
            INSERT INTO #{overflow} VALUES (backend, gen_random_uuid())
            ON CONFLICT (slot) DO UPDATE SET token = excluded.token;
            RETURN;
          END IF;
        SQL
      end

      def revision_suffix_sql
        " || coalesce('/' || overflow, '')" if @nonblocking
      end

      def overflow_condition_sql(connection, value)
        "AND latest.overflow IS NOT DISTINCT FROM #{connection.quote(value)}" if @nonblocking
      end

      def retention_sql(retain)
        return unless retain

        "IF next_position > #{retain} THEN DELETE FROM #{changes} WHERE position <= next_position - #{retain}; END IF;"
      end

      def overflow = "#{@qualified_name}_overflow"
      def cursor = "#{@qualified_name}_cursor"
      def changes = "#{@qualified_name}_changes"
      def generation = "#{@qualified_name}_generation"
      def observed_setting = @observed_setting
    end
  end
end
