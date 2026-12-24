# frozen_string_literal: true

module Pglpg
  module Knowledge
    # SQL bounds over private graph candidates. These are never evidence.
    # The caller must use the native, viewer-bound reader before counting or
    # returning a match, including competing claims outside the bounds.
    class PostgresFactCandidates
      UNKNOWN_DAY = "99999".freeze

      def initialize(context)
        PostgresGraphDirectory.new(context)
        @graph = context.graph
      end

      # The host supplies a relation exposing subject_id and claim_id.
      # Return one optimistic sort key per host record, with atypical
      # encodings at the front for native verification.
      def days_sql(claims:, subject_label:, subject_key:, records:, from: nil, to: nil)
        db = @graph.connection
        conditions = []
        conditions << "candidate_day >= #{db.quote(from.iso8601)}" if ordinary_day?(from)
        conditions << "candidate_day <= #{db.quote(to.iso8601)}" if ordinary_day?(to)
        bounds = if conditions.any?
          "WHERE candidate_day = '#{UNKNOWN_DAY}' OR (#{conditions.join(' AND ')})"
        end
        rows = day_rows_sql(claims:, subject_label:, subject_key:, records:)
        <<~SQL
          SELECT record_id, MAX(candidate_day) AS upper_day
          FROM (#{rows}) dated
          #{bounds}
          GROUP BY record_id
        SQL
      end

      # The host's proof identifier and clearance are carried through for
      # joining independently verified facts. Neither is trusted by this reader.
      def day_rows_sql(claims:, subject_label:, subject_key:, records:)
        db = @graph.connection
        <<~SQL
          SELECT records.id AS record_id, candidates.proof_id, candidates.clearance,
            #{day_expression(db)} AS candidate_day
          #{candidate_paths(db, claims:, subject_label:, subject_key:, records:)}
          JOIN #{db.quote_table_name(@graph.nodes_table)} claim ON claim.id = candidates.claim_id
        SQL
      end

      def object_rows_sql(claims:, subject_label:, subject_key:, records:, object_label:, object_key:)
        db = @graph.connection
        nodes = db.quote_table_name(@graph.nodes_table)
        edges = db.quote_table_name(@graph.edges_table)
        <<~SQL
          SELECT records.id AS record_id, candidates.proof_id, candidates.clearance,
            object.properties ->> #{db.quote(object_key.to_s)} AS object_uid
          #{candidate_paths(db, claims:, subject_label:, subject_key:, records:)}
          LEFT JOIN #{edges} link ON link.source_id = candidates.claim_id AND link.type = #{db.quote("OBJECT_#{object_label}")}
          LEFT JOIN #{nodes} object ON object.id = link.target_id
            AND object.labels @> ARRAY[#{db.quote(object_label.to_s)}]::text[]
        SQL
      end

      def subject_uids_sql(questions:, key:)
        db = @graph.connection
        nodes = db.quote_table_name(@graph.nodes_table)
        <<~SQL
          SELECT subject.properties ->> #{db.quote(key.to_s)}
          FROM (#{questions}) candidates
          JOIN #{nodes} subject ON subject.id = candidates.subject_id
        SQL
      end

      private

      def candidate_paths(db, claims:, subject_label:, subject_key:, records:)
        nodes = db.quote_table_name(@graph.nodes_table)
        <<~SQL
          FROM (#{claims}) candidates
          JOIN #{nodes} subject ON subject.id = candidates.subject_id
            AND subject.labels @> ARRAY[#{db.quote(subject_label.to_s)}]::text[]
          JOIN (#{records}) records ON records.uid = subject.properties ->> #{db.quote(subject_key.to_s)}
        SQL
      end

      def ordinary_day?(day)
        day && day.year.between?(1600, 9999) && day.jd == Date.new(day.year, day.month, day.day, Date::GREGORIAN).jd
      end

      def day_expression(db)
        # Canonical Date values after the default cutover have the same
        # chronological order as their ISO literals. Unrecognized encodings
        # (including CalendarDate, custom calendars and damaged JSON) must
        # remain candidates for native interpretation.
        pattern = %q{^\{"version":1,"value":\{"type":"date","literal":"((?:1[6-9][0-9]{2}|[2-9][0-9]{3})-[0-9]{2}-[0-9]{2})","start":"2299161\.0"\}\}$}
        "COALESCE(substring(claim.properties ->> 'scalar' FROM #{db.quote(pattern)}), '#{UNKNOWN_DAY}') COLLATE \"C\""
      end
    end
  end
end
