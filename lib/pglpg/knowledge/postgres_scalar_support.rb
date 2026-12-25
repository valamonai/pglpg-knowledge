# frozen_string_literal: true

module Pglpg
  module Knowledge
    # For a pending, single-valued scalar, one current, visible supporting
    # contribution proves inclusion. A missing witness proves nothing. Return
    # uncertain IDs as well, so the session can classify those in full.
    class PostgresScalarSupport
      def initialize(context, questions:, memberships:, contributions:, table:)
        PostgresGraphDirectory.new(context) # requires a trusted, unfiltered graph
        raise ArgumentError unless /\A[a-z][a-z0-9_]{0,39}\z/.match?(table.to_s)

        @name = table.to_s
        @table = %(public."#{@name}")
        @graph = context.graph
        @questions, @memberships, @contributions = questions, memberships, contributions
      end

      # Keep one verified witness per pending scope. All mutable graph links,
      # source revisions, assessments and viewer predicates are rechecked on read.
      # Changing the claim or question invalidates the precomputed identity.
      def install(db, assertions:)
        raise ArgumentError unless /\A[a-z][a-z0-9_]{0,50}\z/.match?(assertions.to_s)

        db.transaction do
          db.execute(<<~SQL)
            CREATE TABLE #{@table} (
              question_id uuid PRIMARY KEY, membership_id bigint NOT NULL, assertion_id bigint NOT NULL,
              claim_id bigint NOT NULL
            );
            CREATE INDEX ON #{@table} (claim_id);
            CREATE FUNCTION public.#{@name}_record() RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog AS $$
            BEGIN
              IF NOT EXISTS (SELECT FROM new_rows WHERE membership_id IS NOT NULL) THEN RETURN NULL; END IF;
              #{insert_sql(db, "new_rows", assertions)};
              RETURN NULL;
            END
            $$;
            CREATE TRIGGER #{@name}_record AFTER INSERT ON public.#{@contributions.quoted_table_name}
              REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION public.#{@name}_record();
            CREATE TRIGGER #{@name}_bind AFTER UPDATE ON public.#{@contributions.quoted_table_name}
              REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION public.#{@name}_record();
            CREATE FUNCTION public.#{@name}_forget() RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog AS $$
            BEGIN
              IF TG_OP = 'TRUNCATE' THEN
                DELETE FROM #{@table};
              ELSIF TG_ARGV[0] = 'claim' THEN
                DELETE FROM #{@table} WHERE claim_id = OLD.id;
              ELSE
                DELETE FROM #{@table} WHERE question_id = OLD.id;
              END IF;
              RETURN NULL;
            END
            $$;
            CREATE TRIGGER #{@name}_claim AFTER UPDATE OR DELETE ON public.#{db.quote_table_name(@graph.nodes_table)}
              FOR EACH ROW EXECUTE FUNCTION public.#{@name}_forget('claim');
            CREATE TRIGGER #{@name}_question AFTER UPDATE OF id, identity_domain, subject_id, property_id,
              scope_digest, scope_version, scope_canonical OR DELETE ON public.#{@questions.quoted_table_name}
              FOR EACH ROW EXECUTE FUNCTION public.#{@name}_forget('question');
            CREATE TRIGGER #{@name}_truncate AFTER TRUNCATE ON public.#{@questions.quoted_table_name}
              FOR EACH STATEMENT EXECUTE FUNCTION public.#{@name}_forget();
            #{insert_sql(db, "public.#{@contributions.quoted_table_name}", assertions)};
          SQL
        end
      end

      # Recover lost witnesses from the immutable ledger. This never
      # publishes a viewer projection or replaces a current witness.
      def backfill(db, assertions:)
        raise AdapterError unless @graph.connection.equal?(db)
        raise ArgumentError unless /\A[a-z][a-z0-9_]{0,50}\z/.match?(assertions.to_s)

        db.execute(insert_sql(db, "public.#{@contributions.quoted_table_name}", assertions))
      end

      # The host provides policy-scoped relations. Subjects expose uid, sources
      # expose revision, and assertions expose a boolean permitted, subject_uid
      # and property_id in addition to immutable ledger columns. With a
      # single-acceptance reader an optional third column holds the pinned
      # version for verified acceptances. A false witness is never a denial.
      def scan(domain:, project:, label:, key:, subjects:, sources:, assertions:, limit:, acceptances: nil, path_index: nil)
        db = @graph.connection
        models = [@questions, @memberships, @contributions, subjects.klass, sources.klass, assertions.klass]
        raise AdapterError unless models.all? { |model| model.lease_connection.equal?(db) }
        raise AdapterError unless db.transaction_open? && %w[repeatable\ read serializable].include?(db.select_value("SHOW transaction_isolation"))
        raise ArgumentError unless limit.is_a?(Integer) && limit.positive?
        raise ArgumentError if path_index && !path_index.is_a?(PostgresPathIndex)

        nodes = db.quote_table_name(@graph.nodes_table)
        edges = db.quote_table_name(@graph.edges_table)
        scope = { edges:, nodes:, memberships: @memberships.quoted_table_name,
                  contributions: @contributions.quoted_table_name, domain:, project: }
        args = { domain:, project:, label:, key:, subjects:, sources:, assertions:, limit:, nodes:, edges:, path_index:,
                 build_token: path_index&.build_token(db) }
        if acceptances.respond_to?(:with_sql)
          acceptances.with_sql(db, **scope) { |decisions| scan_rows(db, decisions:, **args) }
        else
          scan_rows(db, decisions: acceptances&.sql(db, **scope), **args)
        end
      end

      private

      def scan_rows(db, decisions:, domain:, project:, label:, key:, subjects:, sources:, assertions:, limit:, nodes:, edges:, path_index:, build_token:)
        attribute = db.quote(key.to_s)
        if decisions
          decision_join = "LEFT JOIN (#{decisions}) d ON d.question_id = a.id"
          decision_result = ", CASE WHEN a.valid AND link.source_id = a.source_id AND link.target_id = a.claim_id " \
                            "AND subject.target_id = a.subject_id THEN d.version_id END AS accepted_version"
        end
        if path_index
          # Persist only graph identities. The reader rechecks the live
          # question, selected witness, source, subject and material scopes.
          columns = ", a.assertion_id, a.subject_uid, a.source_revision, a.acceptance_id, a.policy_value"
          decision_result ||= ", NULL::text AS accepted_version"
        end
        # Bound the width of intermediate joins. Discard ledger metadata
        # before looking up graph nodes, then discard node properties before
        # checking edges. All stages use the same authorized snapshot.
        sql = <<~SQL
          WITH sources AS MATERIALIZED (#{sources.to_sql}), subjects AS MATERIALIZED (#{subjects.to_sql}),
          proof AS MATERIALIZED (
            SELECT q.id, q.subject_id, a.source_id, a.id AS assertion_id, a.claim_id, a.source_revision, a.subject_uid,
              #{path_index ? "a.policy_value" : "NULL::integer"} AS policy_value,
              CASE WHEN q.latest_resolution_id = q.effective_acceptance_id THEN q.latest_resolution_id END AS acceptance_id,
              (q.latest_resolution_id IS NULL AND q.effective_acceptance_id IS NULL) AS undecided,
              (a.permitted AND a.claim_id = w.claim_id AND a.stance = 'supports' AND cardinality(a.fields) > 0
              AND a.identity_domain = q.identity_domain AND a.project_key = #{db.quote(project.to_s)}
              AND a.property_id = q.property_id AND m.question_id = q.id AND m.claim_id = w.claim_id
              AND c.membership_id = m.id) AS valid
            FROM #{@questions.quoted_table_name} q
            LEFT JOIN #{@table} w ON w.question_id = q.id
            LEFT JOIN #{@memberships.quoted_table_name} m ON m.id = w.membership_id
            LEFT JOIN #{@contributions.quoted_table_name} c ON c.assertion_id = w.assertion_id
            LEFT JOIN (#{assertions.to_sql}) a ON a.id = w.assertion_id
            WHERE q.identity_domain = #{db.quote(domain)}
          ), visible AS MATERIALIZED (
            SELECT a.id, a.subject_id, a.source_id, a.assertion_id, a.claim_id, a.undecided, a.policy_value, a.subject_uid, a.source_revision, a.acceptance_id,
              (a.valid AND s.revision IS NOT NULL AND i.uid IS NOT NULL
              AND n.properties ->> #{attribute} = i.uid AND n.labels @> ARRAY[#{db.quote(label.to_s)}]::text[]
              AND origin.properties ->> #{attribute} = s.revision
              AND origin.labels @> ARRAY['SourceRevision']::text[]) AS valid
            FROM proof a
            LEFT JOIN sources s ON s.revision = a.source_revision
            LEFT JOIN subjects i ON i.uid = a.subject_uid
            LEFT JOIN #{nodes} n ON n.id = a.subject_id
            LEFT JOIN #{nodes} origin ON origin.id = a.source_id
          )
          SELECT a.id, (a.undecided AND a.valid AND link.source_id = a.source_id AND link.target_id = a.claim_id
            AND subject.target_id = a.subject_id) AS supported #{decision_result} #{columns}
          FROM visible a
          #{decision_join}
          LEFT JOIN #{edges} link ON link.type = 'ASSERTS' AND (link.properties ->> 'assertion_id')::numeric = a.assertion_id
          LEFT JOIN #{edges} subject ON subject.source_id = a.claim_id AND subject.type = #{db.quote("SUBJECT_#{label}")}
          #{path_index ? "" : "ORDER BY a.id DESC LIMIT #{limit}"}
        SQL
        unless decisions
          return path_index ? path_index.replace(db, sql, token: build_token) : db.select_rows(sql)
        end

        # Correlated equality checks against the same ledger are easily
        # estimated as a single match. Repeated scans of materialized proofs
        # would turn a full enumeration into quadratic work.
        db.transaction(requires_new: true) do
          previous = db.select_value("SHOW enable_nestloop")
          db.execute("SET LOCAL enable_nestloop = off")
          restore = -> { db.execute("SET LOCAL enable_nestloop = #{db.quote(previous)}") }
          if path_index
            path_index.replace(db, sql, token: build_token, &restore)
          else
            db.select_rows(sql).tap { restore.call }
          end
        end
      end

      def insert_sql(db, input, assertions)
        <<~SQL
          WITH chosen AS MATERIALIZED (
            SELECT DISTINCT ON (m.question_id) c.assertion_id, m.id AS membership_id, m.question_id, m.claim_id
            FROM #{input} c
            JOIN public.#{@memberships.quoted_table_name} m ON m.id = c.membership_id
            WHERE NOT EXISTS (SELECT FROM #{@table} w WHERE w.question_id = m.question_id)
            ORDER BY m.question_id, c.assertion_id
          )
          INSERT INTO #{@table} (question_id, membership_id, assertion_id, claim_id)
          SELECT q.id, m.membership_id, a.id, a.claim_id
          FROM chosen m
          JOIN public.#{@questions.quoted_table_name} q ON q.id = m.question_id
          JOIN public.#{db.quote_table_name(assertions)} a ON a.id = m.assertion_id AND a.claim_id = m.claim_id
          JOIN public.#{db.quote_table_name(@graph.nodes_table)} claim ON claim.id = a.claim_id
          WHERE a.stance = 'supports' AND claim.properties ->> 'property_id' = q.property_id
            AND claim.properties ->> 'identity_domain' = q.identity_domain
            AND claim.properties ->> 'definition_version' = '1'
            AND claim.labels @> ARRAY['CanonicalStatement']::text[]
            AND (a.statement_json::jsonb -> 'value') = jsonb_build_object(
              'type', 'statement', 'property', q.property_id, 'definition_version', 1,
              'subject', jsonb_build_object('type', 'node', 'graph', #{db.quote(@graph.name.to_s)}::text, 'id', q.subject_id::text),
              'value', (claim.properties ->> 'scalar')::jsonb -> 'value', 'qualifiers', '[]'::jsonb)
            AND claim.properties -> 'qualifier_names' = '[]'::jsonb AND claim.properties ? 'scalar'
            AND q.scope_version = 1 AND q.scope_canonical = '["pglpg-statements",1,"scope",' ||
              to_json(q.identity_domain)::text || ',["node",' || to_json(#{db.quote(@graph.name.to_s)}::text)::text ||
              ',"' || q.subject_id || '"],' || to_json(q.property_id)::text || ',1,[]]'
            AND q.scope_digest = encode(sha256(convert_to(q.scope_canonical, 'UTF8')), 'hex')
          ON CONFLICT (question_id) DO NOTHING
        SQL
      end
    end
  end
end
