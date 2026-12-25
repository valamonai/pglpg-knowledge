# frozen_string_literal: true

require "securerandom"

module Pglpg
  module Knowledge
    # A sufficient proof for a single unopposed acceptance. The host must
    # authorize every attachment in the supplied relation and permit reading
    # resolutions and citations for those sources. Complex histories, missing
    # paths and ambiguous evidence stay with the full session reader.
    class PostgresSingleAcceptance
      REFERENCE_BATCH = 100
      STAGING_THRESHOLD = 1_000
      REFERENCE_COLUMNS = "reference_id uuid, ref_node bigint, material_node bigint, version_id text"

      def initialize(resolutions:, considered:, selections:, citations:, attachments:, session:)
        @resolutions, @considered, @selections = resolutions, considered, selections
        @citations, @attachments, @session = citations, attachments, session
      end

      def sql(db, **scope)
        with_sql(db, **scope, stage: false) { |statement| statement }
      end

      def with_sql(db, domain:, project:, stage: true, **graph)
        return enum_for(__method__, db, domain:, project:, stage:, **graph) unless block_given?
        models = [@resolutions, @considered, @selections, @citations, @attachments.klass]
        raise AdapterError unless models.all? { |model| model.lease_connection.equal?(db) }

        references = authorized_references(domain, project)
        return yield(nil) if references.empty?

        actors = authorized_actors(project)
        return yield(nil) if actors.empty?

        if stage && staging_allowed?(db, references.size)
          with_staged_references(db, references) do |authorized|
            yield acceptance_sql(db, authorized:, actors:, domain:, project:, **graph)
          end
        else
          authorized = reference_rows_sql(db, references)
          yield acceptance_sql(db, authorized:, actors:, domain:, project:, **graph)
        end
      end

      private

      def staging_allowed?(db, count)
        count > STAGING_THRESHOLD && db.transaction_open? && !db.preventing_writes? &&
          db.select_value("SELECT NOT current_setting('transaction_read_only')::boolean " \
                          "AND has_database_privilege(current_database(), 'TEMP')") == true
      end

      def reference_rows_sql(db, references)
        "SELECT * FROM jsonb_to_recordset(#{db.quote(JSON.generate(references))}::jsonb) " \
          "AS inputs(#{REFERENCE_COLUMNS})"
      end

      def with_staged_references(db, references)
        table = db.quote_table_name("pg_temp.knowledge_references_#{SecureRandom.hex(8)}")
        # Roll back the creation with its savepoint if loading or reading fails.
        db.transaction(requires_new: true) do
          db.execute("CREATE TEMPORARY TABLE #{table} (#{REFERENCE_COLUMNS}, PRIMARY KEY (reference_id)) ON COMMIT DROP")
          references.each_slice(STAGING_THRESHOLD) do |batch|
            db.execute("INSERT INTO #{table} #{reference_rows_sql(db, batch)}")
          end
          db.execute("ANALYZE #{table}")
          result = yield "SELECT * FROM #{table}"
          db.execute("DROP TABLE #{table}")
          result
        end
      end

      def acceptance_sql(db, authorized:, actors:, edges:, nodes:, memberships:, contributions:, domain:, project:)
        # Enforce exact cardinality *before* checking endpoints, including
        # competing or malformed paths. Never filter a conflicting edge away.
        <<~SQL
          WITH authorized AS (
            #{authorized}
          ), actors AS (
            SELECT * FROM jsonb_to_recordset(#{db.quote(JSON.generate(actors))}::jsonb)
              AS inputs(actor_id text, node_id bigint)
          ),
          candidates AS MATERIALIZED (
            SELECT r.question_id, r.id, r.actor_node_id, i.assertion_id, i.claim_id, c.id AS citation_id,
              a.ref_node, a.material_node, a.version_id
            FROM #{@resolutions.quoted_table_name} r
            JOIN #{@considered.quoted_table_name} i ON i.resolution_id = r.id
            JOIN #{@selections.quoted_table_name} s ON s.resolution_id = r.id
            JOIN #{@citations.quoted_table_name} c ON c.id = s.citation_id
            JOIN authorized a ON a.reference_id = c.reference_id
            JOIN proof witness ON witness.id = r.question_id AND witness.acceptance_id = r.id
              AND witness.valid AND witness.assertion_id = i.assertion_id AND witness.claim_id = i.claim_id
            JOIN actors actor ON actor.node_id = r.actor_node_id AND actor.actor_id = r.actor_id
            WHERE r.action = 'accept' AND r.position = 1 AND r.project_key = #{db.quote(project.to_s)}
              AND i.accepted AND c.assertion_id = i.assertion_id AND c.claim_id = i.claim_id
              AND c.identity_domain = #{db.quote(domain)} AND c.project_key = r.project_key
              AND c.question_id = r.question_id AND NOT c.draft AND c.stance = 'supports'
              AND EXISTS (SELECT FROM (#{@attachments.to_sql}) h
                WHERE h.version_id = a.version_id AND h.source_revision = witness.source_revision)
              AND EXISTS (SELECT FROM #{edges} provider WHERE provider.type = 'PROVIDES'
                AND provider.source_id = witness.source_id AND provider.target_id = a.material_node)
              AND NOT EXISTS (SELECT FROM #{@considered.quoted_table_name} other
                WHERE other.resolution_id = r.id AND other.assertion_id <> i.assertion_id)
              AND NOT EXISTS (SELECT FROM #{@selections.quoted_table_name} other
                WHERE other.resolution_id = r.id AND other.citation_id <> c.id)
              AND NOT EXISTS (SELECT FROM #{memberships} m JOIN #{contributions} k ON k.membership_id = m.id
                WHERE m.question_id = r.question_id AND k.assertion_id <> i.assertion_id)
          ), paths AS MATERIALIZED (
            SELECT n.id, n.properties ->> 'resolution_id' AS resolution_id,
              min(e.target_id) FILTER (WHERE e.type = 'ACCEPTS') AS claim_id,
              min(e.target_id) FILTER (WHERE e.type = 'USES_CITATION') AS citation_node
            FROM #{nodes} n JOIN #{edges} e ON e.source_id = n.id AND e.type IN ('ACCEPTS','USES_CITATION')
            WHERE n.labels @> ARRAY['Resolution']::text[]
            GROUP BY n.id HAVING count(*) = 2
          ), origins AS MATERIALIZED (
            SELECT e.target_id, min(e.source_id) FILTER (WHERE e.type = 'MADE') AS actor_id,
              min(e.source_id) FILTER (WHERE e.type = 'HAS_RESOLUTION') AS question_node
            FROM #{edges} e WHERE e.type IN ('HAS_RESOLUTION','MADE')
            GROUP BY e.target_id HAVING count(*) = 2
          ), evidence AS MATERIALIZED (
            SELECT n.id, n.properties ->> 'citation_id' AS citation_id,
              min(e.target_id) FILTER (WHERE e.type = 'SUPPORTS') AS claim_id,
              min(e.target_id) FILTER (WHERE e.type = 'USES') AS reference_node
            FROM #{nodes} n JOIN #{edges} e ON e.source_id = n.id AND e.type IN ('SUPPORTS','USES','CONTRADICTS')
            WHERE n.labels @> ARRAY['Citation']::text[]
            GROUP BY n.id HAVING count(*) = 2
          )
          SELECT b.question_id, b.id, b.assertion_id, b.claim_id, b.version_id
          FROM candidates b
          JOIN paths p ON p.resolution_id = b.id::text AND p.claim_id = b.claim_id
          JOIN origins o ON o.target_id = p.id AND o.actor_id = b.actor_node_id
          JOIN #{nodes} q ON q.id = o.question_node AND q.labels @> ARRAY['ReviewQuestion']::text[]
            AND q.properties ->> 'question_id' = b.question_id::text
          JOIN evidence v ON v.id = p.citation_node AND v.citation_id = b.citation_id::text
            AND v.claim_id = b.claim_id AND v.reference_node = b.ref_node
        SQL
      end

      def authorized_actors(project)
        ids = @resolutions.where(project_key: project.to_s, action: "accept").distinct.pluck(:actor_id)
        ids.each_slice(REFERENCE_BATCH).flat_map do |batch|
          @session.actors(batch).filter_map do |id, actor|
            { actor_id: id, node_id: Integer(actor.ref.id) } if actor.respond_to?(:ref) && actor.ref
          end
        end
      end

      def authorized_references(domain, project)
        # Reuse native validation of pins, selectors, grants and live materials.
        ids = @citations.where(identity_domain: domain, project_key: project.to_s, draft: false)
                        .distinct.pluck(:reference_id)
        ids.each_slice(REFERENCE_BATCH).flat_map do |batch|
          @session.references_by_id(batch.map { |id| ReferenceId.new(id) }).values.map do |ref|
            material = ref.material
            { reference_id: ref.id.value, ref_node: Integer(ref.ref.id),
              material_node: Integer(material.ref.id), version_id: material.id }
          end
        end
      end
    end
  end
end
