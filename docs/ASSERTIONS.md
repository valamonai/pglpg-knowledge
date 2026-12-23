# Recording source assertions

Each source revision can contribute an observation to an existing canonical statement. If three scorecards give counts of 5, 5 and 3 for the same team and period, recording creates two canonical claims, three immutable assertion records and three keyed links. The operation creates no supporting citations or accepted answers.

## Host setup

Declare a source node and the Statements vocabulary in the graph. The host chooses the source label. Use the same declared label as the edge source.

```ruby
node :SourceRevision
vocabulary.declare_on(self)
edge :ASSERTS, from: :SourceRevision, to: :CanonicalStatement do
  property :assertion_id, :integer, required: true
  key :assertion_id
end
```

Declare the vocabulary's subject, object and concept labels as usual. Configure graph visibility, write policies and a trusted writer grant. See the [runnable host](../examples/recording.rb) for a complete setup.

After installing graph storage, create one table per graph in a host migration on PostgreSQL 18 or later.

```ruby
Pglpg::Knowledge::PostgresAssertions.create_table!(
  graph.connection, table: "score_assertions", nodes_table: graph.nodes_table
)
```

Use a short unqualified table name and an Active Record model mapped to this table on the graph connection. The migration creates foreign keys to both original graph nodes, a retry key, source and claim indexes, and a trigger function named after the table with an `_immutable` suffix. The trigger rejects updates and deletes. Retain the function in database backups and schema dumps. Give the application role only the table and sequence permissions needed to select and insert records. Restrict direct graph mutations to preserve immutable provenance.

Pass the store as the optional `assertions:` keyword on [Host](HOST.md). The block supplies trusted application attributes for the claim node, structural links and assertion edge respectively.

```ruby
store = Pglpg::Knowledge::PostgresAssertions.new(model: ScoreAssertion) do |context:, project:, source:|
  attrs = { level: source.level }
  { claim: attrs, links: attrs, assertion: attrs }
end
```

Derive these attributes from host policy. A restricted source may require a more restrictive edge than a shared claim. A canonical collision cannot silently lower the visibility of an existing candidate.

## Record and read

```ruby
assertion = session.record(
  statement: count,
  source_revision: "card-42/v2",
  fields: ["teams[1].count", "teams[1].name", "period"],
  mapping: "team-count/v1/teams[1]",
  activity: "import-16",
  extractor: "scorecard/v3",
  event_at: Time.utc(2026, 2, 1, 14),
  observed_through: Time.utc(2026, 2, 1, 14, 45)
)

id = assertion.assertion_id
session.assertion(id)     # original snapshot, or nil when absent or invisible
session.current_claim(id) # effective visible claim reference, or nil
session.reproject(id)     # authorized restoration of the original link
```

The result is a frozen `Pglpg::Knowledge::Assertion`. It carries the logical assertion ID, source revision, original source and canonical claim references, typed statement snapshot, ordered fields (including repetitions), mapping, actor ID, extraction activity, extractor version and creation time. Persist the logical ID in a decision snapshot. Physical edge IDs can change during reconstruction.

Pass optional `event_at:` and `observed_through:` values as Ruby `Time` objects. The assertion preserves unknown times as nil and exposes its database creation time as `recorded_at`. A changed time, including changing nil to a known value, requires a new revision or mapping. Existing hosts must [add both time columns](VIEWS.md#upgrade-an-existing-host).

By default the retry key is the identity domain, project key, source revision and mapping. Use a stable mapping with a version and output slot when one property occurs many times. Supply nonblank string, integer or symbol identifiers. They share their string representation. The source directory must accept string revision keys. Use a new revision or mapping for a changed source, different value, reordered field list or changed extractor. Identical retries retain the original actor and activity and create no extra audit event.

## Record observation provenance

```ruby
assertion = session.record(
  statement: count, source_revision: "card-42/v2", fields: ["teams[1].count"],
  mapping: "team-count/v1/teams[1]", activity: "import-16", extractor: "scorecard/v3",
  stance: :supports, confidence: 0.8, observed_at: Time.utc(2026, 2, 1, 14, 45),
  locators: ["page 2", "table 1 row 3"], import_key: "scorecards/card-42/v2/team-1",
  metadata: { classification: "checked", note: "Compared with the printed card" }
)
```

Use `:supports` or `:refutes` for the observation's stance toward the statement. Confidence is a finite number from 0 to 1. `observed_at` records when the observation was made as a Ruby `Time` normalized to UTC at microsecond precision. `locators` holds an ordered array of nonblank strings. `metadata` holds a JSON object with string keys, including symbol keys normalized on input. Omitted stance, confidence, observation time and import key remain nil. Locators default to an empty array and metadata defaults to an empty object. These inputs are stored on each assertion and shared canonical claims can have observations with different provenance.

An explicit `import_key` identifies one observation in the identity domain and project. Reusing it with a different source revision, mapping, canonical statement, field list, extractor or provenance fails. Use a different key for a new observation, including one from the same source revision and mapping. A keyless call and a keyed call have separate retry identities. Include the upstream identifier for each observation when building stable keys for an import.

`session.record_many(source_revision:, records:)` accepts 1 to 100 hashes in input order. Each hash supplies `statement`, `fields`, `mapping`, `activity` and `extractor` plus its own optional times and observation provenance. The batch commits every assertion and audit together. A retry returns data in input order.

Existing installations can run `PostgresAssertions.add_observation_columns!(connection, table: "score_assertions")` in a host migration. Add the earlier time columns first if they are absent. The migration preserves existing assertion IDs and recording times.

## Permissions and atomicity

- Resolve `actors.current_id(context:, project:)` from the authenticated actor. The source batch adapter returns objects exposing a visible node `ref`. Never accept a raw source node from the caller as authorization.
- The host grants `permissions.record?(context:, project:, source:, statement:, mapping:, fields:, activity:, extractor:)` explicitly. Both ingestion and reconstruction also pass each supplied time as a keyword to this callback. Require the trusted graph writer and authorize every affected label and edge.
- When any observation provenance is present, the host must also return literal true from `permissions.record_observation?(context:, project:, source:, statement:, stance:, confidence:, observed_at:, locators:, import_key:, metadata:)`. The assertion's existing read gates protect all of this provenance. Apply the appropriate assertion visibility for the most restricted data it carries. Audit events carry the action and logical assertion ID.
- Grant `allowed_ids` for `:sources` (revision strings) and `:assertions` (typed IDs). The graph must also expose the original source, assertion edge, canonical node and complete statement, including restricted qualifiers. Missing and inaccessible records both return nil to a permitted project reader.
- The host transaction must share the checked-out connection with the graph, assertion model and audit writer. The store uses a savepoint so a rejected write cannot leave a partial claim when a caller rescues inside an outer transaction. Use Read Committed for the concurrent insert-or-reuse path. At stricter isolation levels, retry serialization failures at the transaction boundary.
- An invalid proposition raises `InvalidStatement` with its ingestion `validation`. Invalid metadata raises `ArgumentError`. Rejected graph writes, hidden sources and incompatible retries raise `AccessDenied`. Audit failures propagate. The audit payload contains `action` and `assertion_id`.

## Rebuilding and consolidation

The default `KeyedEdges` projection inserts a required integer assertion key unique across the edge type. Existing edges must have exactly the recorded source and claim. To restore lost links, a trusted host can enumerate authoritative IDs and call `reproject` on each. A replay of an intact projection is a no-op. Missing links are restored and audited. Conflicting endpoints are refused.

For consolidation, pass `redirects:` as a callable receiving `assertion:`, `context:` and `project:`. The host resolves an authorized final target and returns its canonical node ref, the original claim for no redirect, or nil if unavailable. The session rechecks visibility and domain on the destination. Redirects never rewrite stored snapshots or move the original edge.

With [question indexing](QUESTIONS.md) enabled, replay also reconciles the contribution of the original assertion against its current revision status and destination.

A different projection can implement `insert(context, assertion, attrs:)` and `endpoints(context, id)` returning a visible pair of refs or nil. The [comparison](PROJECTIONS.md) uses this boundary to test an assertion-node representation.

An evidence request and its clearance change the latest assessment. They preserve the previous substantive verdict for support and confirmed assertion reads.

Use `session.assertion_claims(ids)` for up to 500 assertion IDs. Each authorized pair contains the original observation and its verified current statement record. Use a read snapshot when combining pages.

A supported candidate exposes supporting `assertion_ids`, separate `refutation_ids` and the combined `observation_ids` pinned for review. A refutation by itself cannot create a choice or count toward support.
