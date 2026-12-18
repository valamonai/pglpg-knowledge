# pglpg-knowledge

Configure how people review typed statements. A museum can select one current gallery for an artwork while recognizing several curators. A tournament can review a count separately for each team and period.

Record immutable source assertions in PostgreSQL and reuse a canonical statement for equivalent observations. A source revision and its field references describe where an observation came from. Reviewers can apply stage-specific validation and comparison rules. Store [review questions](docs/QUESTIONS.md) by subject, property and comparison scope. Each reviewer sees conflicts and counts for the reports they can access. The optional [queue index](docs/QUEUE.md) serves page IDs, counts and dashboard summaries for a specific access scope. Locate [reusable passages](docs/REFERENCES.md) in specific material versions. Use [citations](docs/CITATIONS.md) to attribute supporting and contradicting passages to individual claims. Record [review decisions](docs/DECISIONS.md) against that evidence and keep a standing answer visible while investigating new disagreements.

Trace [source provenance](docs/PROVENANCE.md) from a claim to its primary sources. Follow a withdrawn version to dependent claims and decisions. The [interview example](examples/provenance.rb) shows how five publications can share one origin.

Read [accepted facts and decision history](docs/VIEWS.md) by subject and property or by question ID. Use [batched accepted facts](docs/ACCEPTED_FACTS.md) for an ordered set of subjects or questions. The [match example](examples/views.rb) follows a venue correction back to its original programme and keeps an injury count scoped to a team and period.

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

See [recording assertions](docs/ASSERTIONS.md), the [public contract](docs/API.md), [review policies](docs/POLICIES.md), [host responsibilities](docs/HOST.md) and [changelog](CHANGELOG.md).

## Recording a batch

`session.record_many(source_revision: revision, records: rows)` records 1–100 assertions for the same source, actor and project in one transaction. Each row supplies `statement`, `mapping`, `fields`, `activity` and `extractor`. Use distinct mapping slots for different facts. The returned assertions follow input order. Use `record` for individual event times.

With compatible batch APIs in both dependencies and the standard keyed projection, new unqualified scalar statements share graph inserts and verification queries. Existing canonical identities, qualifiers, references and custom projections use ordinary recording inside the transaction. Hosts must authorize every mapping and each assertion ID and keep audit writes inside that transaction.

## Installing and evaluating 0.1.0

The package targets Ruby 4.0+, pglpg 0.5.x, pglpg-statements 0.1.x and PostgreSQL 18+ for persistence. Rails is optional. The [release review](docs/RELEASE-0.1.0.md) lists checks still required before publication. For a local candidate use the [clean installation procedure](docs/RELEASING.md).

Two complete hosts share the PostgreSQL adapters and use different review rules. Each starts in an empty disposable database, indexes the queue, selects versioned citations, verifies a decision and rolls back.

- [Historical research](examples/historical_research.rb) accepts two contributors to one manuscript. Both need independent attribution.
- [Financial reporting](examples/financial_reporting.rb) accepts one amount per year, normalizes units and records an evidence-backed restatement without exposing it to a reader lacking clearance.

Read the [integration and migration checklist](docs/RELEASING.md#integrating-a-host) before using an indexed queue. A decision records an authorized selection under the host's policy. The host owns source authenticity, retention, authorization and publication.

## Development

Use Ruby 4.0 or later. Bundler resolves [pglpg-statements](https://rubygems.org/gems/pglpg-statements) 0.1.x and [pglpg](https://rubygems.org/gems/pglpg) 0.5.x from RubyGems. The [isolated consumer](docs/RELEASING.md#clean-installation-check) checks both minimum versions. Both `require "pglpg-knowledge"` and `require "pglpg/knowledge"` load the library. The basic examples and contract tests run without Rails or a database connection. To include the PostgreSQL 18 tests, set `PGLPG_KNOWLEDGE_DATABASE_URL` to a dedicated test database before running the suite. The [recording](examples/recording.rb), [five scorecards](examples/questions.rb), [queue](examples/queue.rb), [reference](examples/references.rb), [citation](examples/citations.rb), [decision](examples/decisions.rb), [provenance](examples/provenance.rb) and [views](examples/views.rb) examples use that variable. Use a separate database for the [projection benchmark](docs/PROJECTIONS.md).

```sh
bundle install
bundle exec rspec --order random
bundle exec ruby examples/collection.rb
bundle exec ruby examples/tournament.rb
bundle exec ruby examples/historical_research.rb
bundle exec ruby examples/financial_reporting.rb
gem build pglpg-knowledge.gemspec --strict
```

MIT licensed. See [LICENSE](LICENSE).
