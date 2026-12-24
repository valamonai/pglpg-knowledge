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

## Installing the 0.3.0 prerelease

The package targets Ruby 4.0+, pglpg 0.6.x, pglpg-statements 0.2.1.pre.2 and PostgreSQL 18+ for persistence. Rails is optional. For a local build use the [clean installation procedure](docs/RELEASING.md).

Two complete hosts share the PostgreSQL adapters and use different review rules. Each starts in an empty disposable database, indexes the queue, selects versioned citations, verifies a decision and rolls back.

- [Historical research](examples/historical_research.rb) accepts two contributors to one manuscript. Both need independent attribution.
- [Financial reporting](examples/financial_reporting.rb) accepts one amount per year, normalizes units and records an evidence-backed restatement without exposing it to a reader lacking clearance.

Read the [integration and migration checklist](docs/RELEASING.md#integrating-a-host) before using an indexed queue. A decision records an authorized selection under the host's policy. The host owns source authenticity, retention, authorization and publication.

## Development

Use Ruby 4.0 or later. The repository includes the verified Statements prerelease in `vendor/cache`. Bundler installs core 0.6.x from RubyGems. Both `require "pglpg-knowledge"` and `require "pglpg/knowledge"` load the library. The basic examples and contract tests run without Rails or a database connection. To include the PostgreSQL 18 tests, set `PGLPG_KNOWLEDGE_DATABASE_URL` to a dedicated test database before running the suite. The [recording](examples/recording.rb), [five scorecards](examples/questions.rb), [queue](examples/queue.rb), [reference](examples/references.rb), [citation](examples/citations.rb), [decision](examples/decisions.rb), [provenance](examples/provenance.rb) and [views](examples/views.rb) examples use that variable. Use a separate database for the [projection benchmark](docs/PROJECTIONS.md).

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

## Reading reviews in batches

Use `session.review_with_history(id)` to read a review, its view, visible history
and verified assertion pairs together. Pass `history: false` when history is
unnecessary. For queues, `session.each_review_question` streams visible
questions in descending ID order. `session.review_questions(ids)` rehydrates
a bounded page of typed IDs. These queue items include provenance counts and
authorized assertion pairs. Use the full reader for decisions and history.
Keep all pairs inside the same authorized read. Submit commands with the
original review token so the locked write can check current inputs again.

`Pglpg::Knowledge::QueueSnapshot.build(session, audience:, revision:) { |item| ... }`
retains only IDs that match the host predicate. The host must supply a nonempty
audience key including project and viewer, and a callable returning a version
string that changes transactionally with every permission, membership,
decision, source and other eligibility change. Check `valid?(audience:, revision:)`
against the current version before using size, page or following. Reauthorize
page contents and fall back to live reads on any mismatch. Avoid this index
for time-dependent permissions or when complete invalidation is unavailable.

A permissions adapter can implement `with_assertion_read(**scope) { ... }`
to batch source and entity checks during one verification phase. Yield once
and discard temporary lookups in an ensure block, even on failure. Never
share those lookups across policy callbacks, users or write phases.

For repeated single-question lookups, a host can pass a
`PostgresQuestions::ReviewInputs.new { |row| ... }` instance as
`review_inputs:`. Keep the instance local to the host's authorized read path.
Return an immutable version that changes with every dependency of the question's
eligible assertions and provenance, including membership, source revision,
visibility and policy. Return `nil` whenever the host cannot verify that version.
The cache reuses verified inputs for the same graph, viewer, temporal scope,
project, domain, registry and question identity. Each read uses its current
question row and builds its own decisions, review tokens and citations.

A host that sets a transaction-local PostgreSQL statement timeout can include
`Pglpg::Knowledge::ScopedReads` in a `Pglpg::Context` subclass. Call
`context.with_scoped_reads { ... }` inside the open graph transaction to run
ordinary compiled reads for that context under one savepoint. Handle
`Pglpg::QueryTimeout` outside the block so the savepoint can roll back first.
Reads with explicit timeout options, reads with other contexts and reads outside
the block use the core reader's timeout and savepoint behavior.

Only a trusted writer with unrestricted access to a private, non-temporal
graph may also implement `unfiltered_knowledge_graph?` returning true.
This enables direct PostgreSQL endpoint reads for references, citations
and decisions inside the scope. Leave this off for any filtered graph.
The host still authorizes each supplied assertion, material and citation.
A permissions adapter implementing `visible_materials(ids:, **scope)` must
apply the full materials policy and return authorized records keyed by ID.

Use `session.review_lock_inputs(id)` for lock discovery. It includes visible
historical suppliers when a previous decision considered other assertions.
After locking, fetch the review again. A callable `token:` on `resolve` can
compare the locked review and observations to an earlier review after adding
citations. A three-argument callable also receives visible history. Reject
unexpected changes before returning the current token. The resolver checks
the token again after policy callbacks and before writing.

`QueueSnapshot#refresh` requires a complete set of affected question IDs and
the same audience and starting revision. Rebuild or use live reads when the
host cannot enumerate every dependency change. The supplied block classifies
each newly authorized question, including those previously absent.

For a short-lived draft, `inputs.checkpoint(limit:)` returns an optional
in-process copy of the authorized question inputs. It excludes review tokens,
rows, sessions and callbacks. Hold it only in a trusted process, bound to the
same viewer and draft, and supply it as `checkpoint:` to a new reader with
a new live version callback. The host must track all eligibility dependencies
across requests, including policy changes. Never accept a checkpoint from a
client. Discard it if the viewer or policy cannot be reauthorized. The ordinary
reader runs on a miss. Only use stable graph, registry and viewer keys.

## Tracking changes for a cached snapshot

`Pglpg::Knowledge::PostgresChangeJournal` stores batches of affected keys in
PostgreSQL. The application chooses the dependencies to track and supplies
triggers that call the journal's `append_function` with a change kind and a
`text[]` of affected keys. Pass the reserved kind `invalidate` when a change
requires rebuilding the snapshot.

```ruby
journal = Pglpg::Knowledge::PostgresChangeJournal.new(name: "review_changes", change_limit: 256)
connection.transaction { journal.install(connection) }
```

Use `revision(connection)` as the snapshot token. A revision read closes the
current batch for subsequent writes on that connection. It does not persist
any data and works in a read-only transaction. Journal writes and token changes
roll back with their originating writes, including within savepoints.

During refresh, read the current token, the result of
`impacts(connection, from: old_token, to: current_token)`, and the affected data
in the same consistent database snapshot. The result contains distinct keys
grouped by change kind. A `nil` result calls for rebuilding or using the live
reader. The journal tracks changes only. The application remains responsible
for authorizing each audience and reading current data.

For bounded history use `journal.install(connection, retain: 1024)` in the
install transaction. Every insert prunes older complete batches atomically.
Expired snapshots require a full refresh. On a schema-only restore the
revision is nil until the first journaled write creates the singleton cursor.
By default the cursor serializes writers through commit. Where multiple
writers can hold application locks in different orders, construct the journal
with `nonblocking: true` for both installation and runtime. A contending
writer changes a token in its own backend slot without waiting for the cursor.
The next refresh observes the changed vector and rebuilds. Keep revision
strings opaque and never truncate a vector. A busy workload may rebuild often.

### Private graph identity lookups

`Pglpg::Knowledge::PostgresGraphDirectory.new(context)` requires a trusted
writer for a private, non-temporal graph that explicitly declares
`unfiltered_knowledge_graph?`. Keep it behind host authorization.
Use `refs(label:, property:, values:)` for unique string properties,
`values(property:, refs:)` to recover strings, and
`incoming_ids_sql(targets:, types:)` as a candidate subquery in a host join.
Always resolve candidates through the authorized session before presentation.

### Sharing an authorized queue

`PostgresQueueProjection.new(table: :queue_checkpoints)` stores descending
question IDs, exceptional classifications and the exact audience and
revision. Install it once with `install(connection)`. After committing a
consistent read, use `publish(connection, snapshot, audience:, revision:,
classifications:)`. Pass `previous:` and `from:` to advance unchanged order
without rewriting the ID list. A failed conditional update is a cache miss.
`fetch(connection, audience:, revision:)` returns the snapshot and
classifications for an exact match. The default 64 slots bound the number
of audiences. Set a host limit on enumeration size and protect the table
from client access. Recheck the revision after reading and authorize each
displayed page. Include the policy version and viewer in the audience.

`PostgresScalarSupport` is an optional accelerator for unfiltered private
graphs with immutable assertion rows, UUID questions and integer membership
and claim IDs. Supply the context, question, membership and contribution
models and a table name. Call `install(connection, assertions: table_name)`
in a migration. It checks existing rows and follows inserts and membership
bindings. It records at most one matching unqualified version-one scalar
per question. Changes to claim nodes or question identity discard the proof.

Call `scan` inside a repeatable-read or serializable transaction on the
same connection. Supply policy-scoped subject UIDs and source revisions,
and a ledger relation with subject_uid, property_id and a boolean permitted
that includes viewer access, assessment eligibility and supported types.
Use only when one visible supporting contribution establishes inclusion.
Classify drafts and every unproven row with the ordinary session. A missing
proof never establishes that a question is hidden. Ignore the shortcut if
the result reaches the scan limit. Rebuild these disposable tables after
changing canonical format or installing a different identity policy.
Use `backfill(connection, assertions: table_name)` to restore missing
witnesses under the same policy.

For a mixed queue, pass a `PostgresSingleAcceptance` to `scan` as
`acceptances:`. Supply resolution, considered-input, selection and
citation models, an authorized session and a policy-scoped attachment
relation exposing `source_revision` and `version_id`. This optional proof
requires immutable ledgers and a host that permits decisions and citations
on those authorized inputs. It verifies the current sole input, actor,
project, evidence, reference pin, supplying source and exact graph paths.
The optional third column is a verified material version. Recheck storage
availability on reuse and invalidate on every path or policy change.
The native `Review#single_acceptance_material` checks the analogous simple
case on an already verified review. Complex decisions use live reads.

`PostgresFactCandidates` generates private candidate SQL for trusted
relations. The claims relation supplies subject_id, claim_id, proof_id and
clearance. The records relation supplies id and uid. Never expose raw
candidates as accepted facts. `ExactDayIndex` takes these rows, the set of
proved question IDs and the reader's clearance. Read `needs_verification`
through a native session before counting or ordering the page. Cache only
for the exact viewer, policy, source scope, clearance and journal revision.

A host supplying `allowed_assertion_rows` must authorize the partitioned
rows just as it authorizes assertion IDs. Opt in to `host_savepoint: true`
only if the host always wraps each write in a savepoint on the graph
connection and propagates exceptions. `insert_bound_contributions: true`
lets new assertions bind directly under the question lock. Replays retain
their serialized membership lookup.
