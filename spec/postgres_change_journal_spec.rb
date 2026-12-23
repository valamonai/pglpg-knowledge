# frozen_string_literal: true

require "securerandom"
require "timeout"
require_relative "spec_helper"

RSpec.describe Pglpg::Knowledge::PostgresChangeJournal do
  let(:journal) { described_class.new(name: "review_journal", change_limit: 3) }
  let(:database) do
    stub_const("ChangeJournalSpecRecord", Class.new(ActiveRecord::Base) { self.abstract_class = true })
  end

  def append(connection, kind, *keys, target: journal)
    array = keys.map { |key| connection.quote(key) }.join(", ")
    connection.execute("SELECT #{target.append_function}(#{connection.quote(kind)}, ARRAY[#{array}]::text[])")
  end

  def with_database
    url = ENV["PGLPG_KNOWLEDGE_DATABASE_URL"]
    skip "set PGLPG_KNOWLEDGE_DATABASE_URL to run PostgreSQL checks" if url.to_s.empty?

    database.establish_connection(url)
    database.with_connection { |connection| yield connection }
  ensure
    database.remove_connection
  end

  def with_journal
    with_database do |connection|
      connection.transaction do
        journal.install(connection)
        yield connection
        raise ActiveRecord::Rollback
      end
    end
  end

  def commit_with(connection, target, label)
    connection.transaction do
      append(connection, "source", label, target:)
      yield if block_given?
      target.revision(connection)
    end
  end

  def serialized_commits(connection, target)
    ready = Queue.new
    release = Queue.new
    first = Thread.new do
      database.with_connection do |writer|
        commit_with(writer, target, "first") do
          ready << :first_append
          release.pop
        end
      end
    end
    expect(Timeout.timeout(5) { ready.pop }).to eq(:first_append)

    second = Thread.new do
      database.with_connection do |writer|
        ready << writer.select_value("SELECT pg_backend_pid()")
        commit_with(writer, target, "second")
      end
    end
    pid = Integer(Timeout.timeout(5) { ready.pop })
    Timeout.timeout(5) do
      until connection.uncached { connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid}))") > 0 }
        sleep 0.01
      end
    end
    release << :commit
    [first.value, second.value]
  ensure
    release << :commit
    first&.join
    second&.join
  end

  it "rejects unsafe identifiers and invalid limits" do
    expect { described_class.new(name: "bad;name", change_limit: 3) }.to raise_error(ArgumentError)
    expect { described_class.new(name: "review", schema: "other.schema", change_limit: 3) }
      .to raise_error(ArgumentError)
    expect { described_class.new(name: "review", change_limit: "3;") }.to raise_error(ArgumentError)
  end

  it "coalesces writes until a revision is observed, then starts a new batch" do
    with_journal do |connection|
      start = journal.revision(connection)
      append(connection, "source", "a", "a")
      append(connection, "question", "1")
      expect(connection.select_value("SELECT count(*) FROM review_journal_changes")).to eq(1)

      intermediate = journal.revision(connection)
      append(connection, "question", "2")
      latest = journal.revision(connection)
      expect(latest).not_to eq(intermediate)
      expect(journal.impacts(connection, from: start, to: latest)).to eq(
        "source" => ["a"], "question" => ["1", "2"])
      expect(journal.impacts(connection, from: intermediate, to: latest)).to eq("question" => ["2"])
      expect(journal.impacts(connection, from: "missing", to: latest)).to be_nil
    end
  end

  it "restores the previous revision after a savepoint rolls back" do
    with_journal do |connection|
      start = journal.revision(connection)
      append(connection, "question", "1")
      previous = journal.revision(connection)
      connection.transaction(requires_new: true) do
        append(connection, "invalidate")
        expect(journal.impacts(connection, from: previous, to: journal.revision(connection))).to be_nil
        raise ActiveRecord::Rollback
      end
      expect(journal.revision(connection)).to eq(previous)
      expect(journal.impacts(connection, from: start, to: previous)).to eq("question" => ["1"])
    end
  end

  it "expires a revision observed inside a rolled-back savepoint after a repeated-key write" do
    with_journal do |connection|
      start = journal.revision(connection)
      append(connection, "question", "1")
      escaped = nil
      connection.transaction(requires_new: true) do
        escaped = journal.revision(connection)
        raise ActiveRecord::Rollback
      end

      append(connection, "question", "1")
      latest = journal.revision(connection)
      expect(connection.select_value("SELECT count(*) FROM review_journal_changes")).to eq(1)
      expect(latest).not_to eq(escaped)
      expect(journal.impacts(connection, from: escaped, to: latest)).to be_nil
      expect(journal.impacts(connection, from: start, to: latest)).to eq("question" => ["1"])
    end
  end

  it "bounds the total distinct keys even when they span different kinds" do
    with_journal do |connection|
      start = journal.revision(connection)
      append(connection, "source", "1", "2")
      append(connection, "question", "1", "2")
      expect(journal.impacts(connection, from: start, to: journal.revision(connection))).to be_nil
    end
  end

  it "requires a full refresh when journal positions have a gap" do
    with_journal do |connection|
      start = journal.revision(connection)
      3.times do |i|
        append(connection, "source", i.to_s)
        journal.revision(connection)
      end
      latest = journal.revision(connection)
      expect(journal.impacts(connection, from: start, to: latest)).to eq("source" => ["0", "1", "2"])

      connection.execute("DELETE FROM review_journal_changes WHERE position = 2")
      expect(journal.impacts(connection, from: start, to: latest)).to be_nil
    end
  end

  it "chains committed batches in the order of concurrent writers" do
    with_database do |connection|
      # Container port forwarding can give the server a bridge address.
      # Check the client endpoint actually used by libpq.
      host = connection.raw_connection.host.to_s
      local = host.start_with?("/") || ["127.0.0.1", "::1"].include?(host)
      unless local && connection.current_database.end_with?("_test")
        skip "requires a disposable local PostgreSQL test database"
      end

      schema = "journal_spec_#{SecureRandom.hex(8)}"
      target = described_class.new(schema:, name: "review_journal", change_limit: 3)
      connection.transaction do
        connection.execute("CREATE SCHEMA #{schema}")
        target.install(connection)
      end
      begin
        initial = target.revision(connection)
        first, second = serialized_commits(connection, target)
        connection.transaction do
          connection.execute("SET TRANSACTION READ ONLY")
          expect(target.revision(connection)).to eq(second)
          expect(target.impacts(connection, from: first, to: second)).to eq("source" => ["second"])
          expect(target.impacts(connection, from: initial, to: second)).to eq("source" => ["first", "second"])
        end
      ensure
        connection.execute("DROP SCHEMA #{schema} CASCADE")
      end
    end
  end
end
