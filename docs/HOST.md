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

## Batched version availability

Use `Pglpg::Knowledge::VersionAvailability` to check a set of pinned material version IDs before serving derived evidence. Decide which results require evidence in the host. The library verifies availability and leaves authoritative records and graph links in place.

- Give each immutable version its own opaque nonempty string ID. Its binding to the source revision and stored bytes must stay fixed for its lifetime. A replacement gets a new ID.
- Pass an opaque nonempty string `audience:` derived by the host from the viewer, tenant or project, and authorization context. Equal keys must have identical access semantics. Pass an opaque nonempty string or integer `revision:` identifying the view of relevant committed graph records and pins.
- Supply `lookup:` as a callable accepting a frozen array of distinct version IDs and the audience and revision keywords. It must resolve each ID in that scope and verify that the pinned version exists in currently accessible storage. Return an array or set of the requested IDs verified as available. Omit missing, withdrawn or unauthorized versions. Return `nil` or raise `VersionAvailability::Unavailable` when the batch cannot be verified. For the latter cases the verifier withholds the entire batch. Unexpected IDs also invalidate the batch. Other exceptions propagate.
- Call `verify(ids, audience:, revision:)` for each read. Test `result.available?(id)` before serving dependent data. Batches are bounded by `batch_size:` (100 by default), and repeated IDs are checked once. Withhold a dependent result if any required version is unavailable.
- For reuse, supply `generation:` as a callable accepting the same scope keywords and returning a current opaque nonempty string or integer token. The token must change when anything can invalidate a result in the scope, including authorization or withdrawal, version retention, legal holds, restoration, missing bytes and storage outages. A database journal alone cannot establish that bytes still exist if the storage can change independently. A TTL alone cannot establish existence. Omit the generation callback if an authoritative token is unavailable.
- Keep the same immutable `VersionAvailability::VersionSet.new(ids)` instance alongside the derived data. Pass it to `verify` with `previous:` set to the prior result. Reuse requires the same verifier, version set object, audience, revision and current generation. Pass a new set after changing the pins. Plain enumerables always perform live checks.
- Return `nil` or raise `VersionAvailability::Unavailable` from the generation callback when the token is uncertain. The verifier checks live on a cache miss or missing proof. If the token changes during live verification, the verifier withholds all batch results. The host can start another checked read. Keep generation tokens immutable in meaning and prevent token reuse across different states, including rollbacks. Inside an uncommitted write, use live-only checks and discard any provisional result on rollback. Publish committed revisions and generation changes with the state they describe.

Availability is established at verification time. For a subsequent fetch or download, the host reauthorizes the request and handles storage errors at access time. A result with `reusable?` true still requires a new call to `verify` before reuse.

A scalar support scan can use `PostgresSingleAcceptance` for a sufficient proof of a single acceptance. The reader checks references through the bound session before joining candidate decisions to the authorized inputs. Scans with more than 1,000 authorized references use a temporary table on the graph connection when the transaction permits it. Small sets and read-only transactions use an inline relation. The temporary relation exists only during the scan and stores the current viewer's verified rows.

Queue checkpoints store canonical lowercase UUIDs in packed form. For maps with more than 1,000 classifications they return an immutable `QueueClassifications` when every key has that form and every classification is a UTF-8 or ASCII string. Use `count_for`, `count_prefix`, and `keys_with_prefix` for counts and membership without building a hash. Use `each_classification(prefix:)` to enumerate distinct classification strings. The prefix key view supports `include?`, `size`, `empty?`, and lazy iteration. Small maps, other key formats, and legacy checkpoints return a frozen hash.

### Optional scalar path index

Install `PostgresPathIndex.new(table:, revision:, contributions:, memberships:)` with `index.install(connection)`. Assign a dedicated table to each graph, domain, project and policy configuration. Treat it as rebuildable trusted data. To build it, provide `path_index: index` to `PostgresScalarSupport#scan` inside a repeatable-read or serializable transaction on the graph connection. The assertions relation must include an integer `policy_value` giving the minimum clearance required for that path. Use host-supplied scopes sufficient to establish every path the builder will persist. A build returns the number of rows indexed. An optional `supplement:` callable can recover unresolved single-contribution acceptances through native review. It receives batches of up to 100 question IDs mapped to their current resolution IDs and returns verified paths keyed by question ID. A path supplies `assertion_id`, `subject_uid`, `source_revision`, `policy_value`, and `version_id`. Only a trusted host adapter should provide this callable. Match the freshly read resolution to the supplied resolution ID and verify its supplying assertion, graph path, exact pinned version, and storage availability. Omit a path whenever native review cannot establish all requirements. Run ordinary viewer authorization independently of the supplement, and recheck the revision before committing the build.

Supply a current authoritative revision token that covers every indexed dependency, including question membership, source bindings, decisions, attachment bindings, graph changes, and any evidence availability assumed by the proof. If a database transaction or journal does not track an external change, include an authoritative external generation or reverify the affected storage live. If inputs can change outside the database snapshot, capture the authoritative token before obtaining any proof inputs and check it before committing a build or serving derived results. Advance the token on changes and never recycle it for a different state.

Read with `index.scan(connection, sources:, subjects:, versions:, clearance:, limit:)` using the same transaction isolation. Each relation must use the graph connection and return unique keys in its named column (`revision`, `uid`, or `version_id`). Supply current viewer scopes. Only enable acceptance proofs where these scopes and the clearance predicate establish all relevant grants, including the particular source attachment, citation, resolution and actor. Use the native reader whenever an independent permission cannot be expressed by those checks.

The index returns descending question IDs with a pending proof and an optional accepted version. A row with neither positive proof is unresolved and requires the native reader. A missing or stale index, or one whose size exceeds the requested bound, requires a full scan. Rebuild transactionally from the native records when the revision changes. Writes to the indexed paths invalidate the current stamp.

Use `index.packed_scan(connection, sources:, subjects:, versions:, clearance:, limit:, audience:, revision:, drafts:)` to construct a packed snapshot and classifications in one read. Pass draft IDs as canonical UUID strings. The supplied block receives the draft and unresolved IDs and returns a hash of results from native review. Return `"pending"` for pending questions, a string classification or immutable version ID for other visible questions, and omit invisible questions. A missing or stale index returns `nil`. The packed query uses the connection's configured PostgreSQL work memory. A host that budgets concurrent aggregate queries can opt into a higher per-query minimum with `packed_work_mem_kib:` on the index. The previous connection setting is restored before returning.

Use `PostgresQueueProjection#synchronize(connection, audience:)` to serialize rebuilds and publication for one audience. Call it outside a transaction, and use the same leased PostgreSQL session for the entire block, including the read transaction and publication after commit. Transaction-pooling proxies cannot preserve that session lock across transactions. The lock may wait for another builder, so keep the block bounded and avoid acquiring locks for other audiences inside it. The lock coordinates builders. Check the current revision and viewer scope as usual before consuming or publishing a checkpoint.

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
