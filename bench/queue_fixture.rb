# frozen_string_literal: true

require_relative "../examples/queue"

module QueueFixture
  Graph = QueueExample::Graph
  Vocabulary = TournamentExample::Vocabulary
  Codec = Pglpg::Statements::Codec

  # Bulk-load a synthetic graph in a fresh schema. Build every identity and
  # scope through the public vocabulary and exercise the normal timed reader.
  def self.claims(db, n)
    db.execute(<<~SQL)
      CREATE TEMP TABLE queue_seed (
        game integer, slot integer, variant integer, claim bigint, question uuid,
        props jsonb, statement_json text, scope_digest text, scope_canonical text
      )
    SQL
    team = Graph.ref(:node, n + 1)
    venue = Graph.ref(:node, n + 2)
    pg = db.raw_connection
    pg.copy_data("COPY queue_seed FROM STDIN", PG::TextEncoder::CopyRow.new) do
      1.upto(n) do |game|
        subject = Graph.ref(:node, game)
        9.times do |index|
          slot = index == 8 ? 0 : index
          period = "period-#{slot}"
          value = index == 8 ? 3 : 5
          statement = if slot == 7
                        Vocabulary.build(subject:, property: :played_at, value: venue)
                      else
                        Vocabulary.build(subject:, property: :injury_count, value:, qualifiers: { team:, period: })
                      end
          identity = Vocabulary.identity_key(statement, domain: "league")
          scope = Vocabulary.scope_key(statement, domain: "league")
          attributes = { property_id: statement.property, definition_version: 1, identity_domain: "league",
                         identity_version: identity.version, identity_digest: identity.digest,
                         qualifier_names: [], qualifier_values: [] }
          if slot != 7
            attributes.merge!(amount: "#{value}.0", unit: "player", approximate: false, scalar: Codec.dump(statement.value),
                              qualifier_names: %w[team period], qualifier_values: ["", Codec.dump(period)])
          end
          id = 6 * n + 3 + (game - 1) * 9 + index
          question = format("%032x", (game - 1) * 8 + slot + 1)
          pg.put_copy_data([game, slot, index == 8 ? 1 : 0, id, question, JSON.generate(attributes),
                            Codec.dump(statement), scope.digest, scope.canonical])
        end
      end
    end
  end

  def self.load(db, n)
    QueueExample.create!
    # KeyedEdges#endpoints_many filters a numeric array. The single-edge
    # JSONB key does not cover that expression. Keep type as a leading
    # column so ANALYZE gathers expression statistics across all edges.
    db.add_index :score_edges, "type, ((properties ->> 'assertion_id')::numeric)",
                 name: :score_edges_assertion_batch
    claims(db, n)
    db.execute(<<~SQL)
      INSERT INTO score_nodes(key_label, labels)
        SELECT 'Match', ARRAY['Match'] FROM generate_series(1, #{n});
      INSERT INTO score_nodes(key_label, labels) VALUES ('Concept', '{Concept}'), ('Venue', '{Venue}');
      INSERT INTO score_nodes(key_label, labels, level)
        SELECT 'SourceRevision', ARRAY['SourceRevision'], CASE WHEN i % 25 = 0 THEN 3 ELSE 1 END
        FROM generate_series(1, #{5*n}) i ORDER BY i;
      INSERT INTO score_nodes(key_label, labels, properties)
        SELECT CASE WHEN slot=7 THEN 'CanonicalEntityStatement_Venue' ELSE 'CanonicalScalarStatement' END,
               CASE WHEN slot=7 THEN ARRAY['CanonicalEntityStatement_Venue','CanonicalStatement','EntityStatement','EntityStatement_Venue','Statement']
                    ELSE ARRAY['CanonicalScalarStatement','CanonicalStatement','ScalarStatement','Statement'] END, props
        FROM queue_seed ORDER BY claim;
      INSERT INTO score_edges(type, source_id, target_id)
        SELECT 'SUBJECT_Match', claim, game FROM queue_seed;
      INSERT INTO score_edges(type, source_id, target_id, properties)
        SELECT CASE WHEN slot=7 THEN 'OBJECT_Venue' ELSE 'QUALIFIER' END, claim,
               CASE WHEN slot=7 THEN #{n+2} ELSE #{n+1} END,
               CASE WHEN slot=7 THEN '{}'::jsonb ELSE '{"position":0,"qualifier":"team"}'::jsonb END
        FROM queue_seed;
      INSERT INTO score_questions(id,identity_domain,subject_id,property_id,scope_version,scope_digest,scope_canonical,lock_version)
        SELECT question, 'league', game, props->>'property_id', 1, scope_digest, scope_canonical, 5
        FROM queue_seed WHERE variant=0 ORDER BY question;
      INSERT INTO score_memberships(question_id, claim_id)
        SELECT question, claim FROM queue_seed;
      INSERT INTO score_assertions(identity_domain,project_key,source_revision,mapping,source_id,claim_id,
                                   actor_id,activity,extractor,statement_json,fields)
        SELECT 'league', 'league', 'card-' || ((game-1)*5+r), 'slot-' || slot,
               #{n+2}+(game-1)*5+r, claim, 'operator', 'import', 'card', statement_json, ARRAY['observation']
        FROM queue_seed CROSS JOIN generate_series(1,5) r
        WHERE variant=CASE WHEN slot=0 AND r=5 THEN 1 ELSE 0 END;
      INSERT INTO score_edges(type,source_id,target_id,properties,level)
        SELECT 'ASSERTS',source_id,claim_id,jsonb_build_object('assertion_id',id),
               CASE WHEN (source_id-#{n+2})%25=0 THEN 3 ELSE 1 END FROM score_assertions;
      INSERT INTO score_contributions(assertion_id, membership_id)
        SELECT a.id, CASE WHEN (source_id-#{n+2})%50=46 THEN NULL ELSE m.id END
        FROM score_assertions a JOIN score_memberships m ON m.claim_id=a.claim_id;
      UPDATE score_questions SET latest_resolution_id=gen_random_uuid(), lock_version=lock_version+1
        WHERE subject_id=#{n} AND property_id='played_at';
      DROP TABLE queue_seed;
    SQL
    %w[nodes edges assertions questions memberships contributions].each { |name| db.execute("ANALYZE score_#{name}") }
  end

  def self.session(n, level, indexed: true)
    accepted = Graph.ref(:node, 6*n + 3 + (n-1)*9 + 7)
    decision = ->(**) { Pglpg::Knowledge::ResolutionSnapshot.new([accepted], []) }
    host = QueueExample::Host.new(indexed:, resolution: decision)
    1.upto(5*n) do |i|
      key = "card-#{i}"
      host.sources[key] = RecordingExample::Source.new(Graph.ref(:node, n+2+i), (i%25).zero? ? 3 : 1)
      host.retired << key if i%50 == 46
    end
    host.bind(Graph.for(viewer: RecordingExample::Viewer.new("operator-#{level}", level, true)))
  end
end
