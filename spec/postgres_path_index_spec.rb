# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Pglpg::Knowledge::PostgresPathIndex do
  let(:pending) { "00000000-0000-0000-0000-000000000003" }
  let(:accepted) { "00000000-0000-0000-0000-000000000002" }
  let(:uncertain) { "00000000-0000-0000-0000-000000000001" }
  let(:decision) { "10000000-0000-0000-0000-000000000002" }
  let(:generation) { { current: "committed-1" } }

  def with_index(packed_work_mem_kib: nil, supplement: nil)
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" unless (url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"])

    stub_const("PathIndexRecord", Class.new(ActiveRecord::Base) { self.abstract_class = true })
    PathIndexRecord.establish_connection(url)
    PathIndexRecord.with_connection do |db|
      db.transaction(isolation: :repeatable_read) do
        db.execute(<<~SQL)
          CREATE TEMP TABLE path_index_memberships (id bigint PRIMARY KEY, question_id uuid);
          CREATE TEMP TABLE path_index_contributions (membership_id bigint, assertion_id bigint);
          INSERT INTO path_index_memberships VALUES
            (1, '#{pending}'), (2, '#{accepted}'), (3, '#{uncertain}');
          INSERT INTO path_index_contributions VALUES (1, 1), (2, 2), (3, 3), (3, 4);
        SQL
        memberships = double(lease_connection: db, quoted_table_name: "path_index_memberships")
        contributions = double(lease_connection: db, quoted_table_name: "path_index_contributions")
        index = described_class.new(table: :catalog_paths, revision: -> { generation[:current] }, memberships:, contributions:,
          packed_work_mem_kib:, supplement:)
        index.install(db)
        yield db, index
        raise ActiveRecord::Rollback
      end
    end
  ensure
    PathIndexRecord.remove_connection if defined?(PathIndexRecord)
  end

  def witnesses
    <<~SQL
      SELECT * FROM (VALUES
        ('#{pending}'::uuid, true, NULL::text, 1::bigint, 'item-a', 'release-a', NULL::uuid, 1),
        ('#{accepted}'::uuid, false, 'file-2', 2::bigint, 'item-b', 'release-b', '#{decision}'::uuid, 2),
        ('#{uncertain}'::uuid, true, NULL::text, 3::bigint, 'item-c', 'release-c', NULL::uuid, 1)
      ) w(id, supported, accepted_version, assertion_id, subject_uid, source_revision, acceptance_id, policy_value)
    SQL
  end

  def scope(db, column, values)
    sql = if values.empty?
      "SELECT NULL::text AS #{column} WHERE FALSE"
    else
      tuples = values.map { |value| "(#{db.quote(value)})" }.join(", ")
      "SELECT * FROM (VALUES #{tuples}) allowed(#{column})"
    end
    double(klass: double(lease_connection: db), to_sql: sql)
  end

  def scan(index, db, limit: 10, clearance: 2, sources: %w[release-a release-b release-c],
           subjects: %w[item-a item-b item-c], versions: %w[file-2])
    index.scan(db, limit:, clearance:, sources: scope(db, "revision", sources),
               subjects: scope(db, "uid", subjects), versions: scope(db, "version_id", versions))
  end

  def packed_scan(index, db, revision: generation.fetch(:current), drafts: [], versions: %w[file-2], &resolve)
    index.packed_scan(db, audience: "reader", revision:, drafts:, limit: 10, clearance: 2,
      sources: scope(db, "revision", %w[release-a release-b release-c]),
      subjects: scope(db, "uid", %w[item-a item-b item-c]), versions: scope(db, "version_id", versions), &resolve)
  end

  it "packs proved rows while delegating drafts and uncertain IDs to live classification" do
    with_index do |db, index|
      index.replace(db, witnesses)
      snapshot, flags = packed_scan(index, db, drafts: [pending]) do |ids|
        expect(ids).to contain_exactly(pending, uncertain)
        { pending => "draft", uncertain => "pending" }
      end

      expect(snapshot.valid?(audience: "reader", revision: generation.fetch(:current))).to be(true)
      expect(snapshot.values).to eq([uncertain])
      expect(flags.to_h).to eq(pending => "draft", accepted => "file-2")
      expect(flags.count_prefix("file-")).to eq(1)
      expect(flags.keys_with_prefix("file-").include?(accepted)).to be(true)
    end
  end

  it "forces native classification when a pinned version is unavailable and declines wrong revisions" do
    with_index do |db, index|
      index.replace(db, witnesses)
      expect(packed_scan(index, db, revision: "stale") { raise "unexpected native scan" }).to be_nil

      snapshot, flags = packed_scan(index, db, versions: []) do |ids|
        expect(ids).to contain_exactly(accepted, uncertain)
        { accepted => "pending" }
      end

      expect(snapshot.values).to eq([pending, accepted])
      expect(flags).to be_empty
    end
  end

  it "limits the optional work-memory setting to the packed query" do
    with_index(packed_work_mem_kib: 32_768) do |db, index|
      index.replace(db, witnesses)
      db.execute("SET LOCAL work_mem = '1MB'")
      ran_packed = false
      allow(db).to receive(:select_rows).and_wrap_original do |read, sql, *args, **kwargs|
        if sql.include?("label_vectors")
          ran_packed = true
          expect(db.select_value("SHOW work_mem")).to eq("32MB")
        end
        read.call(sql, *args, **kwargs)
      end

      snapshot, = packed_scan(index, db) do
        expect(db.select_value("SHOW work_mem")).to eq("1MB")
        {}
      end
      expect(snapshot.values).to eq([pending])
      expect(ran_packed).to be(true)
      expect(db.select_value("SHOW work_mem")).to eq("1MB")
    end
  end

  it "invalidates the stamp after an outside update to the indexed paths" do
    with_index do |db, index|
      index.replace(db, witnesses)
      db.execute("UPDATE catalog_paths SET version_id = NULL")
      expect(scan(index, db)).to be_nil
      expect(packed_scan(index, db) { raise "unexpected native scan" }).to be_nil
    end
  end

  it "preserves descending order and leaves multi-contribution paths unresolved" do
    with_index do |db, index|
      index.replace(db, witnesses)
      rows = scan(index, db)

      expect(rows).to eq([[pending, true, nil], [accepted, false, "file-2"], [uncertain, false, nil]])
    end
  end

  it "requires current source, subject, clearance and version grants" do
    with_index do |db, index|
      index.replace(db, witnesses)

      [
        { clearance: 1 }, { subjects: %w[item-a item-c] },
        { sources: %w[release-a release-c] }, { versions: [] }
      ].each do |restrictions|
        rows = scan(index, db, **restrictions)
        expect(rows).to include([pending, true, nil])
        expect(rows).not_to include([accepted, false, "file-2"])
      end
    end
  end

  it "declines a stale or oversized index" do
    with_index do |db, index|
      index.replace(db, witnesses)

      expect(scan(index, db, limit: 2)).to be_nil
      generation[:current] = "committed-2"
      expect(scan(index, db)).to be_nil
    end
  end

  it "withholds proofs when the authoritative revision changes during a scan" do
    with_index do |db, index|
      index.replace(db, witnesses)
      allow(db).to receive(:select_rows).and_wrap_original do |read, sql, *args, **kwargs|
        rows = read.call(sql, *args, **kwargs)
        generation[:current] = "committed-2" if sql.include?("WITH src AS MATERIALIZED")
        rows
      end

      expect(scan(index, db)).to be_nil
    end
  end

  it "rejects a build whose authorization started under an older revision" do
    with_index do |db, index|
      index.replace(db, witnesses)
      token = index.build_token(db)
      generation[:current] = "committed-2"

      expect do
        index.replace(db, witnesses, token:)
      end.to raise_error(Pglpg::Knowledge::StaleReview)

      generation[:current] = token
      expect(scan(index, db)).to include([accepted, false, "file-2"])
    end
  end

  it "uses native supplement results only for the indexed acceptance and supplying assertion" do
    supplied = { assertion_id: 9, subject_uid: "item-b", source_revision: "release-b", policy_value: 2, version_id: "file-2" }
    supplement = lambda do |candidates|
      expect(candidates).to eq(accepted => decision)
      { accepted => supplied }
    end
    with_index(supplement:) do |db, index|
      native_only = witnesses.sub("'file-2', 2::bigint", "NULL::text, 2::bigint")
      index.replace(db, native_only)
      expect(scan(index, db)).to include([accepted, false, nil])

      supplied[:assertion_id] = 2
      index.replace(db, native_only)
      expect(scan(index, db)).to include([accepted, false, "file-2"])
    end
  end

  it "does not stamp a build when the authoritative revision changes during supplementation" do
    supplement = lambda do |candidates|
      expect(candidates).to eq(accepted => decision)
      generation[:current] = "committed-2"
      {}
    end
    with_index(supplement:) do |db, index|
      native_only = witnesses.sub("'file-2', 2::bigint", "NULL::text, 2::bigint")
      expect do
        db.transaction(requires_new: true) { index.replace(db, native_only) }
      end.to raise_error(Pglpg::Knowledge::StaleReview)

      expect(scan(index, db)).to be_nil
    end
  end

  it "preserves the previous index if the rebuild rolls back" do
    with_index do |db, index|
      index.replace(db, witnesses)

      db.transaction(requires_new: true) do
        index.replace(db, <<~SQL)
          SELECT w.* FROM (#{witnesses}) w WHERE w.id <> '#{accepted}'::uuid
        SQL
        raise ActiveRecord::Rollback
      end

      expect(scan(index, db)).to include([accepted, false, "file-2"])
    end
  end
end
