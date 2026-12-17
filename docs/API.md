# Public contract

## Definitions and versions

`Pglpg::Knowledge.define(vocabulary:) { ... }` binds a registry to one `Pglpg::Statements::Vocabulary`. Use `single :name` for one accepted answer per scope or `multiple :name` for coexisting answers. Neither declaration restricts how many candidates may be considered. See [review policies](POLICIES.md) for constraints, scope, comparison and selection validation.

Both declarations take an optional `version:` and default to the highest registered definition at configuration time. Register each earlier version explicitly to review historical data. `review.rule(:name, version: 1)` returns an immutable rule with `property`, `version`, `cardinality`, the definition's `scope`, the `conflicts` policy and frozen `constraints`. Duplicate or unconfigured rules raise `ConfigurationError`. Unknown vocabulary properties and versions raise `Pglpg::Statements::ValidationError`.

## Sessions

`review.for(context, project:, host:)` requires a viewer-bound pglpg context, a stable project key and a [Host](HOST.md). Keep sessions request-local. Create a new session when switching viewer, project or identity domain.

`session.keys(statement)` validates the recorded version and graph and returns `Keys`. Its `statement` key includes the complete proposition. Its `scope` key groups comparable candidates without their proposed values. Both use the host's identity domain. A missing required qualifier can yield a nil scope. Keep it ungrouped until the scope is known. Key computation neither persists a record nor grants access to the referenced nodes. Verify full canonical content on digest reuse.

`session.actors(ids)`, `projects(ids)`, `sources(ids)` and `materials(ids)` return hashes of permitted records keyed by ID. Each nonempty request uses one batch grant and at most one batch fetch. Absent and invisible records are omitted. Use stable scalar IDs or the logical IDs below.

`session.transaction { |audit| ... }` delegates to the host. Call `audit.call(event)` within the block for a transaction-scoped audit append. Let exceptions propagate to the transaction owner. A retained callback raises `AdapterError` after the block exits.

## Source assertions

With an assertion store configured, `session.record` returns an immutable assertion. Use `session.assertion(id)` for the original, `session.current_claim(id)` for a visible redirect and `session.reproject(id)` to restore a missing graph link. See [assertions](ASSERTIONS.md) for the API, retry key and permission contract.

## Material versions and references

With [reference storage](REFERENCES.md) configured, `session.materials(ids)` resolves authorized `MaterialVersion` snapshots. Pass one to `session.locate(material:, selector:)` to create or reuse a reference. Use `session.reference(id)` for a typed `ReferenceId` and `session.references_for(version_id)` for the visible list on one material version. Reference lookup grants no support for a claim on its own.

## Claim citations

The [citation adapter](CITATIONS.md) adds `session.cite(question_id:, claim:, supplied_by:, reference_id:, stance:)`, `session.citation(id)` and `session.citations_for(question_id:, claim:)`. A confirmed `CitationId` can be selected for an acceptance or publishing check. Separate opt-in suggestions require explicit reviewer confirmation.

## Review decisions

With [PostgresResolutions](DECISIONS.md), `session.review(question_id)` returns the question, visible citations, latest decision, effective acceptance and a token. Submit `session.resolve(question_id:, token:, action:, claims: [], citation_ids: [], reason: nil)` to append a resolution. Pass the token the reviewer saw. Read authorized history with `session.resolutions_for(question_id)`. A privileged operator can repair decision pointers with `session.rebuild_resolutions(question_id)`.

## Knowledge views

Use `session.views(subject: match, property: :played_at)` for every scope or `session.views(question_id: id)` for one. Each call to `reviews`, `candidates`, `conflicts`, `accepted(as_of: nil)` or `history(as_of: nil)` returns an array under current permissions. An optional `Time` sets an inclusive decision cutoff. See [knowledge views](VIEWS.md) for the result fields, time semantics and required host migration.

## Source provenance

With the [source provenance adapter](PROVENANCE.md), `session.provenance_for(question_id:, claim:)` returns a candidate's citations, source trace and separate counts. List visible material versions with `session.versions_for(source_ref)`. Follow upstream dependencies with `session.origins_for(version_id)` or downstream claims and decisions with `session.evidence_impact(version_id)`. A traversal that exceeds its authorized result limits raises `TraversalLimit`.

## Logical IDs and read queries

`Pglpg::Knowledge::QuestionId.new(value)` and `Pglpg::Knowledge::AssertionId.new(value)` wrap an opaque nonblank string or positive integer. The stored value and `to_s` are strings. Equal textual values compare equal only within the same ID type. The authoritative store allocates each ID once and retains it across rebuilds. The host maps IDs to physical keys. For instance, the tournament example uses an integer assertion key.

```ruby
query = session.questions.pending.for_subject(artwork)
page = query.page(2).per(25)
page.ids
page.to_a
page.count
query.summary
session.questions.find(question_id)
```

Queries are immutable. Only `ids`, `to_a`, `count`, `summary` and `find` execute. Use `pending`, `reviewed`, `conflicting`, `for_subject`, `for_property`, `for_project` and `search` to filter. Use `order(:asc)` or `order(:desc)` for stable ID order. The [queue guide](QUEUE.md) covers summary fields, refreshes and visibility. Pages start at 1 and default to 25 rows. Both pagination arguments must be positive integers. Counts, summary and lookup retain all filters and ignore page bounds. A row must expose a typed `id`. `find` accepts only a QuestionId and returns nil for an absent or hidden question. The host supplies the remaining row fields. The [PostgreSQL question adapter](QUESTIONS.md) returns viewer-specific candidates, counts, conflicts, state and standing answers.

Missing permission adapters, invalid grants and revoked project membership fail closed with `AccessDenied`. A malformed host response raises `AdapterError`. The host must enforce [record visibility](HOST.md) inside its own queries.
