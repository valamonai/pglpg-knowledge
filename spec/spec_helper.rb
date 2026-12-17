# frozen_string_literal: true

require "pglpg-knowledge"
require_relative "../examples/collection"
require_relative "../examples/tournament"

RSpec.shared_context "collection" do
  let(:catalog) { CollectionExample::Catalog.new }
  let(:context) { CollectionExample::Graph.for(viewer: :curator) }
  let(:host) { catalog.host }
  let(:session) { CollectionExample::Review.for(context, project: :collection, host:) }
  let(:question) { CollectionExample::Catalog::Question }
  let(:artwork) { CollectionExample::Artwork }
end
