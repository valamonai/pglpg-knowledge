# frozen_string_literal: true

require_relative "spec_helper"
require "active_record/connection_adapters/postgresql_adapter"

RSpec.describe Pglpg::Knowledge::ScopedReads do
  let(:connection) { instance_double(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter, transaction_open?: true) }
  let(:graph) { instance_double(Pglpg::Graph, connection:) }
  let(:context_class) { Class.new(Pglpg::Context) { include Pglpg::Knowledge::ScopedReads } }
  let(:context) { context_class.new(graph, :curator) }
  let(:sql) { instance_double(Pglpg::Sql, to_s: "SELECT 1", binds: []) }

  before do
    allow(graph).to receive(:with_connection).and_yield(connection)
    allow(connection).to receive(:select_all).with("SELECT 1", "Pglpg", []).and_return([{ "value" => 1 }])
  end

  it "shares one savepoint for reads with the host's timeout" do
    expect(connection).to receive(:transaction).with(requires_new: true).once.and_yield
    expect(connection).not_to receive(:select_value)

    result = context.with_scoped_reads { [context.read(sql), context.read(sql)] }
    expect(result).to eq([[{ "value" => 1 }], [{ "value" => 1 }]])
  end

  it "uses core timeout handling for an explicit timeout and a different context" do
    other = context_class.new(graph, :visitor)
    expect(connection).to receive(:transaction).with(requires_new: true).exactly(3).times.and_yield
    expect(connection).to receive(:select_value).with("SELECT current_setting('statement_timeout')").ordered.and_return("8s")
    expect(connection).to receive(:select_value).with("SELECT set_config('statement_timeout', '25', true)").ordered
    allow(connection).to receive(:quote).with("8s").and_return("'8s'")
    expect(connection).to receive(:select_value).with("SELECT set_config('statement_timeout', '8s', true)").ordered

    context.with_scoped_reads do
      context.read(sql, timeout: 25)
      allow(Pglpg.configuration).to receive(:statement_timeout).and_return(nil)
      other.read(sql)
    end
  end

  it "lets cancellation reach the savepoint and restores the enclosing context" do
    other = context_class.new(graph, :visitor)
    rolled_back = false
    expect(connection).to receive(:transaction).with(requires_new: true).exactly(2).times do |&read|
      read.call
    rescue ActiveRecord::QueryCanceled
      rolled_back = true
      raise
    end
    allow(connection).to receive(:select_all).and_raise(ActiveRecord::QueryCanceled)

    context.with_scoped_reads do
      expect { other.with_scoped_reads { other.read(sql) } }.to raise_error(Pglpg::QueryTimeout)
      expect(rolled_back).to be(true)
      allow(connection).to receive(:select_all).and_return([])
      expect(context.read(sql)).to eq([])
    end
  end

  it "requires an open graph transaction and uses core reads after leaving the scope" do
    allow(connection).to receive(:transaction_open?).and_return(false)
    expect { context.with_scoped_reads { raise "unexpected read" } }.to raise_error(Pglpg::Knowledge::AdapterError)

    allow(connection).to receive(:transaction_open?).and_return(true)
    expect(connection).to receive(:transaction).with(requires_new: true).twice.and_yield
    allow(Pglpg.configuration).to receive(:statement_timeout).and_return(nil)
    context.with_scoped_reads { context.read(sql) }
    expect(context.read(sql)).to eq([{ "value" => 1 }])
  end
end
