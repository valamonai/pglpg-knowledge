# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Pglpg::Knowledge::Session do
  include_context "collection"
  let(:scope) { { context:, project: :collection } }

  it "refuses absent or incomplete permissions" do
    expect { Pglpg::Knowledge::Host.new }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { host.with(permissions: Object.new) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { host.with(audit: nil) }.to raise_error(Pglpg::Knowledge::ConfigurationError)
    expect { host.with(questions: nil) }.to raise_error(Pglpg::Knowledge::ConfigurationError)
  end

  it "requires an explicit grant before resolving the identity domain" do
    allow(catalog).to receive(:project?).and_return(:allowed)
    expect(catalog).not_to receive(:identity_domain)
    expect { session }.to raise_error(Pglpg::Knowledge::AccessDenied)
  end

  it "rejects unrecognized projects, viewers and empty domains" do
    review = CollectionExample::Review
    expect { review.for(context, project: :other, host:) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { review.for(nil, project: :collection, host:) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    allow(catalog).to receive(:identity_domain).and_return(" ")
    expect { session }.to raise_error(Pglpg::Knowledge::ConfigurationError)
  end

  %i[actors projects sources materials].each do |kind|
    it "authorizes and loads #{kind} in one batch each" do
      expect(catalog).to receive(:allowed_ids).with(**scope, kind:, ids: [1, 2, 3]).once.and_return([1, 3])
      expect(catalog).to receive(:fetch_many).with(**scope, ids: [1, 3]).once.and_return(1 => :first, 2 => :hidden, 3 => :last)
      expect(session.public_send(kind, [1, 2, 1, 3])).to eq(1 => :first, 3 => :last)
    end
  end

  it "does not fetch invisible or missing sources" do
    expect(catalog).not_to receive(:fetch_many)
    expect(session.sources(["unknown"])).to eq({})
    expect(session.materials([])).to eq({})
  end

  it "rejects a malformed grant or batch response" do
    allow(catalog).to receive(:allowed_ids).and_return([99], nil, [1])
    allow(catalog).to receive(:fetch_many).and_return(nil)
    expect { session.sources([1]) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { session.sources([1]) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { session.sources([1]) }.to raise_error(Pglpg::Knowledge::AdapterError)
  end

  it "denies later reads after a grant is revoked" do
    bound = session
    allow(catalog).to receive(:project?).and_return(false)
    expect(catalog).not_to receive(:fetch_many)
    expect { bound.sources(["card-1"]) }.to raise_error(Pglpg::Knowledge::AccessDenied)
    expect { bound.keys(CollectionExample::Location) }.to raise_error(Pglpg::Knowledge::AccessDenied)
  end

  it "delegates transaction ownership, scopes audit and refuses a retained callback" do
    callback = nil
    expect(catalog).to receive(:transaction).with(**scope).and_yield
    expect(catalog).to receive(:append).with(**scope, event: :examined).once
    session.transaction do |audit|
      callback = audit
      audit.call(:examined)
    end
    expect { callback.call(:examined) }.to raise_error(Pglpg::Knowledge::AdapterError)
  end

  it "propagates an audit failure so a host transaction can roll back" do
    state = []
    allow(catalog).to receive(:transaction) do |&work|
      before = state.dup
      begin
        work.call
      rescue RuntimeError
        state.replace(before)
        raise
      end
    end
    allow(catalog).to receive(:append).and_raise("could not audit")
    expect do
      session.transaction do |audit|
        state << :pending
        audit.call(:added)
      end
    end.to raise_error("could not audit")
    expect(state).to be_empty
  end
end
