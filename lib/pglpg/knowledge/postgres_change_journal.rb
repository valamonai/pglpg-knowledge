# frozen_string_literal: true

require "json"

module Pglpg
  module Knowledge
    # Transactional change batches for callers that maintain a separate snapshot.
    # Install in a PostgreSQL transaction and call the append function with a
    # kind and text[] of affected keys from the same transaction as each write.
    # Use the reserved kind "invalidate" to require a full refresh.
    class PostgresChangeJournal
      IDENTIFIER = /\A[a-z][a-z0-9_]{0,39}\z/
      TOKEN = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/

      def initialize(name:, change_limit:, schema: "public")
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
      end

      def append_function = "#{@qualified_name}_append"

      def install(connection)
        raise ArgumentError, "expected an open transaction" unless connection.transaction_open?

        connection.execute(<<~SQL)
          CREATE TABLE #{cursor} (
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
          CREATE VIEW #{generation} AS
          SELECT coalesce(changes.token, cursor.initial_token) AS token, cursor.position
          FROM #{cursor} AS cursor
          LEFT JOIN #{changes} AS changes USING (position);

          CREATE FUNCTION #{append_function}(kind text, keys text[]) RETURNS void
          LANGUAGE plpgsql SET search_path = pg_catalog AS $$
          DECLARE
            writer_id xid8 := pg_current_xact_id();
            last_change #{changes}%ROWTYPE;
            next_position bigint;
            previous_token uuid;
            batch_impacts jsonb;
            write_key_count integer := 0;
          BEGIN
            IF kind IS NULL OR kind = '' THEN RAISE EXCEPTION 'expected a change kind'; END IF;
            IF kind <> 'invalidate' AND coalesce(cardinality(keys), 0) = 0 THEN RETURN; END IF;
            IF array_position(keys, NULL) IS NOT NULL THEN kind := 'invalidate'; END IF;
            -- Subsequent writes can reuse the batch until a reader observes its token.
            SELECT changes.* INTO last_change
            FROM #{changes} AS changes JOIN #{cursor} USING (position);
            IF last_change.writer = writer_id
              AND last_change.token::text IS DISTINCT FROM current_setting('#{observed_setting}', true) THEN
              IF last_change.impacts ? 'invalidate' OR (last_change.impacts -> kind) @> to_jsonb(keys) THEN
                -- A read inside a rolled-back savepoint can escape without its observed setting.
                UPDATE #{changes} SET token = gen_random_uuid() WHERE position = last_change.position;
                RETURN;
              END IF;
              write_key_count := last_change.key_count - coalesce(jsonb_array_length(last_change.impacts -> kind), 0);
              keys := keys || ARRAY(SELECT jsonb_array_elements_text(last_change.impacts -> kind));
              batch_impacts := last_change.impacts;
            ELSE
              -- This row stays locked through commit, so batch positions follow commit order.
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
            ELSE
              UPDATE #{changes} SET token = gen_random_uuid(), impacts = batch_impacts, key_count = write_key_count
              WHERE position = last_change.position;
            END IF;
          END
          $$;
        SQL
      end

      def revision(connection)
        # A subsequent write in this transaction must leave the observed batch intact.
        connection.uncached do
          connection.select_value(<<~SQL)
            SELECT set_config('#{observed_setting}', token::text, true) FROM #{generation}
          SQL
        end
      end

      # Returns distinct keys by kind, or nil when a full refresh is required.
      # Run alongside the caller's other reads in a consistent snapshot.
      def impacts(connection, from:, to:)
        return unless TOKEN.match?(from) && TOKEN.match?(to)

        events = connection.uncached do
          connection.select_rows(<<~SQL)
            SELECT change.position, change.impacts::text, latest.position
            FROM #{changes} AS change CROSS JOIN #{generation} AS latest
            WHERE change.position >= (SELECT position FROM #{changes} WHERE previous_token = #{connection.quote(from)})
              AND change.position <= latest.position AND latest.token = #{connection.quote(to)}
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

      def cursor = "#{@qualified_name}_cursor"
      def changes = "#{@qualified_name}_changes"
      def generation = "#{@qualified_name}_generation"
      def observed_setting = @observed_setting
    end
  end
end
