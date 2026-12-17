# Host integration

The application depends on pglpg-knowledge. Knowledge depends on pglpg-statements and pglpg. Statements owns vocabulary and normalization. Core owns physical graph storage. No host application classes are required.

## Adapter contract

Build `Pglpg::Knowledge::Host.new` with the eight required adapters below and optional citation, assertion, reference, resolution and provenance adapters. Each callback receives `context:` and `project:`. Derive the actor from `context.viewer`. The additional keywords are listed in the table.

| Adapter | Required methods | Responsibility |
| --- | --- | --- |
| `permissions` | `project?`, `allowed_ids(kind:, ids:)` | Return literal true for project access and an array of permitted IDs within the supplied batch. |
| `actors` | `fetch_many(ids:)` | Return visible actor records keyed by ID. |
| `projects` | `fetch_many(ids:)`, `identity_domain` | Return visible projects and a stable nonblank domain string for canonical identity. |
| `sources` | `fetch_many(ids:)` | Return authorized immutable source revisions keyed by revision ID. |
| `materials` | `fetch_many(ids:)` | Return authorized material versions keyed by version ID. |
| `questions` | `fetch(operation:, filters:)` | Execute viewer-specific queries for `:list`, `:ids`, `:summary`, `:count` and `:find`. |
| `transactions` | `transaction(&block)` | Yield once inside the host transaction. Propagate exceptions and roll back all writes. |
| `audit` | `append(event:)` | Append the event and authenticated actor in that transaction. Raise on failure. |
| `citations` (optional) | `fetch_many(ids:)` or [PostgresCitations](CITATIONS.md) | Resolve visible citation IDs to `Pglpg::Knowledge::CitationLink` values. The PostgreSQL adapter also persists attributions. |

Configure `resolutions:` with [PostgresResolutions](DECISIONS.md) to record decisions. Supply a shared signing key, a review revision callback, actor graph refs, resolution visibility and a `permissions.resolve?` grant. Keep pointer repair behind the separate `permissions.rebuild_resolutions?` grant.

The same adapters serve [knowledge views](VIEWS.md). Retain the exact source revisions, material versions, actors and graph links needed for historical reads. Add the [two observation columns](VIEWS.md#upgrade-an-existing-host) when upgrading an existing assertion store.

Use `provenance:` with [SourceProvenance](PROVENANCE.md) for upstream and reverse dependency queries. Add the graph edges, grant `:dependencies` by edge ref, and optionally supply visible source profiles and independent assessments.

An optional `assertions:` store enables [recording and projection](ASSERTIONS.md). Provide `actors.current_id`, an explicit `permissions.record?` grant, and batch permissions for source revisions and logical assertion IDs. The assertion table belongs to the host. The default projection uses a single keyed edge.

Configure `references:` with [PostgresReferences](REFERENCES.md) for protected passages. Return immutable material snapshots from the material directory, grant version and reference IDs separately, and require `permissions.locate?` for creation and reuse.

For a custom reader, a [citation requirement](POLICIES.md#citation-checks) uses `permissions.allowed_ids` with `kind: :citations`. Resolve each allowed ID through its authorized, immutable evidence path. Omit stale, missing or inaccessible references and material versions. Return a hash such as `{ 17 => Pglpg::Knowledge::CitationLink.new(key, :supports) }`, using the complete domain-scoped statement identity key from the stored target. Only `:supports` can qualify. Keep `:contradicts` as a separate stance. Never construct the target from the candidate being validated.

The batch kind is the adapter name. Authorize the IDs together and reapply visibility at load time. Only return requested records. The session checks membership again on execution. The host remains responsible for access changes during a query and visibility of every field it returns.

For a built-in implementation, configure [PostgresQuestions](QUESTIONS.md) together with PostgresAssertions. This adds transactional question indexing and replay to assertion writes.

Question filters may include `state:`, `conflicting:`, `subject:`, `property:`, `project:` and `search:`. List and ID pages add `page:`, `per:` and optional `order:`. Find adds a typed `id:`. Compute membership, current status and conflicts from visible candidates in one consistent snapshot. Resolve an effective decision before testing its visibility to prevent a hidden replacement from revealing an earlier answer. Apply eligibility before ordering, counting and pagination. Include a stable ID as the final ordering key. Return an array of distinct questions or typed IDs, a nonnegative count, a `QueueSummary` or one question or nil for lookup. See the [indexed queue](QUEUE.md) for the access key and refresh contract. Never expose hidden material in aggregates.

## Ownership and transaction boundary

| Record | Authoritative writer |
| --- | --- |
| Actors, projects, source revisions, material versions and permissions | Host application |
| Canonical statement | Statements storage in a host-selected identity domain |
| Assertion ID, immutable provenance, question ID and membership | Host persistence adapter using one transactional writer per record |
| Immutable material binding and reference ID | Host reference store on the graph connection |
| Confirmed citations and optional suggestion history | Host citation store with immutable attribution rows |
| Decisions, considered assertions, selected citations and current question pointers | Host resolution store under the question lock |
| Source dependencies, withdrawal status and independence assessments | Host graph writer and version directory |
| Graph links such as ASSERTS | Projection writer using the same transaction and stable authoritative IDs |
| Audit events | Host audit adapter |

The host supplies these stores. The host migration explicitly installs the assertion table. Binding a session allocates no tables. A canonical node can serve as the candidate for both entity and scalar values. A source assertion records provenance. Supporting evidence requires separate attribution. Rebuilding a projection must retain logical IDs.

For PostgreSQL, bind the host's stores to the same checked-out connection as the graph. Implement `transaction(context:, project:, &work)` by delegating to `context.graph.connection.transaction(&work)`. Execute the indexed question queries with bound values and batched lookups on that connection. Use the same snapshot for reads that must agree.

For a Rails host, use the same adapter methods with Active Record relations scoped to the viewer. Configure the graph and models on the same connection pool and database role. Join an existing application transaction when present. Keep authorization, stale checks, normalized writes, graph projections and audit on that connection. Defer external delivery until commit. The [collection example](../examples/collection.rb) is a read-only fixture and refuses transactions.
