# pglpg-knowledge

Configure how people review typed statements. A museum can select one current gallery for an artwork while recognizing several curators. A tournament can review a count separately for each team and period.

This development version provides stage-specific validation, comparison rules, stable ID types, viewer-bound adapter calls and a query interface. The host supplies storage and authorization. Ingestion, evidence attribution, decisions and a PostgreSQL queue implementation are future work.

## Example

```ruby
require "pglpg/knowledge"

vocabulary = Pglpg::Statements.define do
  property :stored_at do
    subject :Artwork
    object :Gallery
  end

  property :curator do
    subject :Artwork
    object :Person
  end
end

review = Pglpg::Knowledge.define(vocabulary:) do
  single :stored_at
  multiple :curator
end

# The host supplies the graph, signed-in viewer and adapters.
knowledge = review.for(graph.for(viewer: viewer), project: :collection, host: host)
pending = knowledge.questions.pending.for_subject(artwork)
pending.page(1).per(25).to_a
pending.count
knowledge.questions.find(Pglpg::Knowledge::QuestionId.new("gallery-1"))
```

A single-choice property may have competing candidates. Its policy describes how many answers can be accepted in one comparison scope. The vocabulary defines that scope. [Tournament](examples/tournament.rb) uses team and period. [Collection](examples/collection.rb) includes a runnable read-only adapter.

See the [public contract](docs/API.md), [review policies](docs/POLICIES.md), [host responsibilities](docs/HOST.md) and [changelog](CHANGELOG.md).

## Development

Use Ruby 4.0 or later. Bundler pins a public development commit of [pglpg-statements](https://github.com/valamonai/pglpg-statements) alongside [pglpg](https://github.com/valamonai/pglpg) 0.5.x. Set `STATEMENTS_PATH` to test a local checkout instead. Both `require "pglpg-knowledge"` and `require "pglpg/knowledge"` load the library. The examples and contract tests run without Rails or a database connection.

```sh
bundle install
bundle exec rspec --order random
bundle exec ruby examples/collection.rb
bundle exec ruby examples/tournament.rb
gem build pglpg-knowledge.gemspec --strict
```

MIT licensed. See [LICENSE](LICENSE).
