# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Pglpg::Knowledge::PostgresSingleAcceptance do
  let(:ref_id) { "00000000-0000-0000-0000-000000000001" }
  let(:question_id) { "00000000-0000-0000-0000-000000000002" }
  let(:resolution_id) { "00000000-0000-0000-0000-000000000003" }
  let(:scope) do
    { domain: "archives", project: "catalog", edges: "acceptance_edges", nodes: "acceptance_nodes",
      memberships: "acceptance_memberships", contributions: "acceptance_contributions" }
  end

  def setup(db)
    db.execute(<<~SQL)
      CREATE TEMP TABLE proof (id uuid, acceptance_id uuid, assertion_id bigint, claim_id bigint,
        source_revision text, source_id bigint, valid boolean);
      CREATE TEMP TABLE acceptance_resolutions (id uuid, question_id uuid, actor_node_id bigint,
        actor_id text, action text, position bigint, project_key text);
      CREATE TEMP TABLE acceptance_considered (resolution_id uuid, assertion_id bigint, claim_id bigint, accepted boolean);
      CREATE TEMP TABLE acceptance_selections (resolution_id uuid, citation_id bigint);
      CREATE TEMP TABLE acceptance_citations (id bigint, reference_id uuid, assertion_id bigint, claim_id bigint,
        identity_domain text, project_key text, question_id uuid, draft boolean, stance text);
      CREATE TEMP TABLE acceptance_memberships (id bigint, question_id uuid);
      CREATE TEMP TABLE acceptance_contributions (membership_id bigint, assertion_id bigint);
      CREATE TEMP TABLE acceptance_nodes (id bigint PRIMARY KEY, labels text[], properties jsonb);
      CREATE TEMP TABLE acceptance_edges (source_id bigint, target_id bigint, type text);
      INSERT INTO proof VALUES ('#{question_id}', '#{resolution_id}', 1, 10, 'release-1', 100, true);
      INSERT INTO acceptance_resolutions VALUES ('#{resolution_id}', '#{question_id}', 20, 'reviewer', 'accept', 1, 'catalog');
      INSERT INTO acceptance_considered VALUES ('#{resolution_id}', 1, 10, true);
      INSERT INTO acceptance_selections VALUES ('#{resolution_id}', 3);
      INSERT INTO acceptance_citations VALUES (3, '#{ref_id}', 1, 10, 'archives', 'catalog', '#{question_id}', false, 'supports');
      INSERT INTO acceptance_nodes VALUES
        (30, ARRAY['Resolution'], jsonb_build_object('resolution_id', '#{resolution_id}')),
        (40, ARRAY['ReviewQuestion'], jsonb_build_object('question_id', '#{question_id}')),
        (50, ARRAY['Citation'], jsonb_build_object('citation_id', '3'));
      INSERT INTO acceptance_edges VALUES (30, 10, 'ACCEPTS'), (30, 50, 'USES_CITATION'), (20, 30, 'MADE'),
        (40, 30, 'HAS_RESOLUTION'), (50, 10, 'SUPPORTS'), (50, 60, 'USES'), (100, 70, 'PROVIDES');
    SQL
  end

  def with_database
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" unless (url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"])

    stub_const("AcceptanceProbeRecord", Class.new(ActiveRecord::Base) { self.abstract_class = true })
    AcceptanceProbeRecord.establish_connection(url)
    AcceptanceProbeRecord.with_connection do |db|
      db.transaction(isolation: :repeatable_read) do
        setup(db)
        yield db
        raise ActiveRecord::Rollback
      end
    end
  ensure
    AcceptanceProbeRecord.remove_connection if defined?(AcceptanceProbeRecord)
  end

  def reader(db)
    models = %i[resolutions considered selections citations].to_h do |table|
      [table, double(lease_connection: db, quoted_table_name: "acceptance_#{table}")]
    end
    attachments = double(klass: double(lease_connection: db),
                         to_sql: "SELECT 'release-1' AS source_revision, 'file-1' AS version_id FROM generate_series(1, 2)")
    described_class.new(**models, attachments:, session: double).tap do |acceptances|
      # These are the outputs of the native viewer-scoped directories.
      allow(acceptances).to receive(:authorized_actors).and_return([{ node_id: 20, actor_id: "reviewer" }])
      allow(acceptances).to receive(:authorized_references).and_return(
        [{ reference_id: ref_id, ref_node: 60, material_node: 70, version_id: "file-1" }] +
        (2..1001).map do |number|
          { reference_id: format("00000000-0000-0000-0001-%012x", number),
            ref_node: 600 + number, material_node: 700 + number, version_id: "file-#{number}" }
        end
      )
    end
  end

  def query(db, sql)
    db.select_rows("WITH proof AS (SELECT * FROM pg_temp.proof) SELECT * FROM (#{sql}) decisions")
  end

  def staging_relations(db)
    db.select_values(<<~SQL)
      SELECT relname FROM pg_class WHERE relnamespace = pg_my_temp_schema() AND relkind = 'r'
        AND relname LIKE 'knowledge_references_%'
    SQL
  end

  it "analyzes bounded staged inputs and proves the same acceptance as inline inputs" do
    with_database do |db|
      acceptances = reader(db)
      expected = query(db, acceptances.sql(db, **scope))
      rows = acceptances.with_sql(db, **scope) do |sql|
        table = staging_relations(db).sole
        expect(db.select_value("SELECT reltuples FROM pg_class WHERE relname = #{db.quote(table)}")).to eq(1001)
        query(db, sql)
      end

      expect(rows).to eq(expected).and eq([[question_id, resolution_id, 1, 10, "file-1"]])
      expect(staging_relations(db)).to be_empty
    end
  end

  it "keeps inline compatibility on write-preventing connections" do
    with_database do |db|
      acceptances = reader(db)
      allow(db).to receive(:preventing_writes?).and_return(true)
      rows = acceptances.with_sql(db, **scope) do |sql|
        expect(staging_relations(db)).to be_empty
        query(db, sql)
      end
      expect(rows.size).to eq(1)
    end
  end

  it "rolls back staging after a failed SQL read and keeps the enclosing transaction usable" do
    with_database do |db|
      acceptances = reader(db)
      expect do
        acceptances.with_sql(db, **scope) do
          expect(staging_relations(db).size).to eq(1)
          db.select_value("SELECT 1 / 0")
        end
      end.to raise_error(ActiveRecord::StatementInvalid)
      expect(staging_relations(db)).to be_empty
      expect(query(db, acceptances.sql(db, **scope)).size).to eq(1)
    end
  end
end
