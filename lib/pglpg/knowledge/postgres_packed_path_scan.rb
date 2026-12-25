# frozen_string_literal: true

require "base64"
require "json"

module Pglpg
  module Knowledge
    # Build the same packed UUID and classification vectors as a checkpoint
    # restore. Only IDs without a positive proof cross as individual values.
    class PostgresPackedPathScan
      def initialize(db, paths:, sources:, subjects:, versions:, clearance:, drafts:)
        @db = db
        @paths = paths
        @draft_filter = drafts.empty? ? "" : "AND NOT EXISTS (SELECT FROM drafts d WHERE d.id = v.question_id)"
        @scoped = <<~SQL
          src AS MATERIALIZED (#{sources.to_sql}), sub AS MATERIALIZED (#{subjects.to_sql}),
          ver AS MATERIALIZED (SELECT DISTINCT version_id FROM (#{versions.to_sql}) allowed_versions),
          drafts AS MATERIALIZED (
            SELECT DISTINCT value::uuid AS id
            FROM jsonb_array_elements_text(#{db.quote(JSON.generate(drafts))}::jsonb)
          ),
          visible AS (
            SELECT p.question_id, p.acceptance_id, v.version_id
            FROM #{paths} p
            LEFT JOIN ver v ON p.version_id = v.version_id
            WHERE p.assertion_id IS NOT NULL AND p.policy_value <= #{clearance}
              AND EXISTS (SELECT FROM src s WHERE s.revision = p.source_revision)
              AND EXISTS (SELECT FROM sub i WHERE i.uid = p.subject_uid)
          )
        SQL
      end

      def uncertain_ids(limit)
        @db.select_values(<<~SQL)
          WITH #{@scoped}
          SELECT question_id::text FROM #{@paths} WHERE assertion_id IS NULL
          UNION SELECT question_id::text FROM visible WHERE acceptance_id IS NOT NULL AND version_id IS NULL
          UNION SELECT id::text FROM drafts
          LIMIT #{limit + 1}
        SQL
      end

      def checkpoint(resolved, uncertain:, audience:, revision:, limit:)
        unless resolved.is_a?(Hash) && resolved.values.all?(String) && (resolved.keys - uncertain).empty?
          raise ArgumentError, "expected classifications for requested exception IDs"
        end

        row = @db.select_rows(<<~SQL).first
          WITH #{@scoped},
          facts AS MATERIALIZED (
            SELECT v.question_id AS id, v.acceptance_id IS NULL AS pending, v.version_id AS label
            FROM visible v
            WHERE (v.acceptance_id IS NULL OR v.version_id IS NOT NULL) #{@draft_filter}
            UNION ALL
            SELECT key::uuid, value = 'pending', value
            FROM jsonb_each_text(#{@db.quote(JSON.generate(resolved))}::jsonb)
          ),
          labels AS (
            SELECT label COLLATE "C" AS label, count(*) AS count
            FROM facts WHERE NOT pending GROUP BY label COLLATE "C"
          ),
          dictionary AS MATERIALIZED (
            SELECT label, (row_number() OVER by_label - 1)::int AS ordinal,
              (sum(count) OVER by_label)::int AS cumulative_count,
              (sum(octet_length(label)) OVER by_label)::int AS end_offset
            FROM labels WINDOW by_label AS (ORDER BY label)
          ),
          pending_vector AS (
            SELECT count(*) AS pending_count, string_agg(uuid_send(id), ''::bytea ORDER BY id DESC) AS pending_ids
            FROM facts WHERE pending
          ),
          class_vectors AS (
            SELECT count(*) AS classified_count, string_agg(uuid_send(f.id), ''::bytea ORDER BY f.id DESC) AS classified_ids,
              string_agg(int4send(d.ordinal), ''::bytea ORDER BY f.id DESC) AS class_ids
            FROM facts f JOIN dictionary d ON f.label COLLATE "C" = d.label
            WHERE NOT f.pending
          ),
          label_vectors AS (
            SELECT int4send(0) || COALESCE(string_agg(int4send(end_offset), ''::bytea ORDER BY ordinal), ''::bytea) AS offsets,
              int4send(0) || COALESCE(string_agg(int4send(cumulative_count), ''::bytea ORDER BY ordinal), ''::bytea) AS sums,
              convert_to(string_agg(label, '' ORDER BY ordinal), 'UTF8') AS labels
            FROM dictionary
          )
          SELECT pending_count + classified_count, #{encoded("pending_ids")}, #{encoded("classified_ids")}, #{encoded("class_ids")},
            #{encoded("offsets")}, #{encoded("sums")}, #{encoded("labels")}
          FROM pending_vector CROSS JOIN class_vectors CROSS JOIN label_vectors
        SQL
        return if row.first > limit

        ids, *classifications = row.drop(1).map { |vector| Base64.decode64(vector) }
        [QueueSnapshot.__send__(:new, ids, audience, revision),
         QueueClassifications.__send__(:new, *classifications)]
      end

      private

      def encoded(column) = "encode(COALESCE(#{column}, ''::bytea), 'base64')"
    end
    private_constant :PostgresPackedPathScan
  end
end
