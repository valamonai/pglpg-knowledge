# Scoped review questions

A question asks which values are credible for one subject, property and comparison scope. Its UUID remains stable when the first report disappears or a different candidate becomes the standing answer. Each candidate retains its complete statement and all eligible assertion IDs.

## Try the five scorecards

Run `bundle exec ruby examples/questions.rb` with `PGLPG_KNOWLEDGE_DATABASE_URL` pointing to an empty disposable PostgreSQL database. The [example](../examples/questions.rb) creates fixtures inside a transaction and rolls them back.

| Team | Period | Reported counts | Canonical claims | Conflicts |
| --- | --- | --- | --- | --- |
| Home | First | 5, 5, 4 | 2 | 1 |
| Away | First | 3 | 1 | 0 |
| Home | Second | 7 | 1 | 0 |

Two reports of five injuries share a claim. The report of four injuries raises a disagreement. The other team and period each have their own question. An incomplete required separator leaves the assertion ungrouped. A property without separators has a defined empty scope.

## Install the index

Install the graph and [assertions](ASSERTIONS.md) first. In a host migration, pass the actual table names. Use one set per graph.

```ruby
Pglpg::Knowledge::PostgresQuestions.create_tables!(
  graph.connection, questions: "score_questions", memberships: "score_memberships",
  contributions: "score_contributions", assertions: "score_assertions", nodes_table: graph.nodes_table
)
```

Map each table to an Active Record model on the same connection as the graph and the assertion store. Pass the following adapter as the `questions:` argument to `Host.new` alongside `assertions: store`. Existing custom question adapters continue to implement `fetch`.

```ruby
index = Pglpg::Knowledge::PostgresQuestions.new(
  questions: ScoreQuestion, memberships: ScoreMembership, contributions: ScoreContribution,
  current: revision_directory.method(:current?),
  provenance: directory.method(:visible_provenance),
  resolution: decisions.method(:visible_snapshot)
)
```

The host implements three callbacks. Each receives `context:` and `project:`.

- `current:` receives `assertion:` and returns true for an active observation or false for a retired one. Base this on authoritative revision status. A viewer losing access must never retire a record. Raise on an unavailable status. The library does not infer revision order from keys.
- `provenance:` receives a batch of authorized `assertions:` and returns a hash keyed by typed assertion ID. Omit entries ineligible for this viewer. Each value is a `Pglpg::Knowledge::Provenance.new(report_id:, source_ids:, evidence_ids:)`. Supply the stable report ID or nil, an array of independent source IDs and an array of evidence IDs explicitly attributed to the claim. Apply viewer grants to each. Use empty arrays when nothing has been attributed. A report can count toward provenance with zero supporting evidence. Counts deduplicate each set separately across eligible assertions.
- Optional `resolution:` receives `question_id:`, `latest_resolution_id:` and `effective_acceptance_id:`. Resolve the exact current pointers, authorize them and return `Pglpg::Knowledge::ResolutionSnapshot.new(considered:, accepted:)` with arrays of canonical claim refs. Include any standing answer in the considered set. Return nil if the snapshot is unavailable. Never fall back to a prior acceptance. Configure the [resolution store](DECISIONS.md) on the host to manage both pointers and record decisions. When enabled, it supplies the authorized snapshot in place of this callback.

## Read as a reviewer

```ruby
query = session.questions.pending.for_subject(match)
questions = query.page(1).per(25).to_a
total = query.count
question = session.questions.find(Pglpg::Knowledge::QuestionId.new(uuid))
```

Each visible question exposes its typed `id`, `subject`, `property`, `state`, `candidates`, `counts`, `conflicts` and `effective_acceptance`. A candidate exposes `claim`, `statement`, `assertion_ids` and `counts`. Both levels provide `counts.reports`, `counts.sources` and `counts.evidence`. Totals can be lower than the sum across candidates.

`conflicts` contains pairs of visible claim refs that disagree under the [property policy](POLICIES.md). Compatible bounds and coexisting participants can share a question. A question without a visible snapshot is pending. A reviewed question reopens if a previously unconsidered value conflicts with a standing answer, or a fresh disagreement arises after a review with no standing answer. Matching reports add provenance. Previously considered alternatives remain visible. Reopening leaves `effective_acceptance` in place.

With [PostgresCitations](CITATIONS.md) enabled, visible attributed references determine evidence counts. The provenance callback continues to control eligibility, report IDs and source IDs.

The adapter reads questions in stable UUID order and checks eligibility before filtering by pending state, counting and paginating. Empty questions are invisible. Use the exact lowercase UUID returned by the adapter. The public result omits global lock versions and raw decision pointers. Each standalone read uses Repeatable Read. For several reads that must agree, open a host transaction at that isolation level before querying. An existing transaction controls its own isolation.

The live reader processes batches of 50 questions, batches keyed edges and source grants, and checks each distinct original canonical claim in a batch through the graph. Large counts can traverse the full eligible domain. Configure the optional [queue index](QUEUE.md) to serve counts, ordered page IDs and summaries from a visibility-specific projection. See the [queue measurements](QUEUE_BENCHMARK.md).

## Writes and replay

`session.record` updates the index in the assertion transaction. The database key includes domain, subject, property, encoding version and scope digest. The writer compares complete canonical content on reuse. The statement vocabulary includes the property definition version in that content. Changing separators requires an explicit migration. Candidate values, permissions and decisions stay outside the key.

One membership connects a question to a current canonical claim. Each immutable assertion has a contribution row whose membership can change or become empty. Concurrent writers serialize changes to an assertion and lock affected questions in UUID order. Membership or provenance changes increment the question's internal lock version. A repeated import with identical membership leaves it unchanged.

When the host retires a revision or redirects a claim after merging subjects, call `session.reproject(assertion_id)` for each affected original in the same host transaction. Record any new revisions in that transaction. A replay checks writer permissions and visibility of the original provenance and any active destination. It moves or removes the contribution, prunes unused memberships, retains the original snapshot and records `question_reindexed` on change. Reads also recheck current status and redirects, omitting stale links until replay.

To rebuild, replay all authoritative IDs with a trusted writer for each project and domain. Preserve question rows, pointers and immutable assertions. Rebuilding empty membership and contribution tables reuses question IDs. Never infer removals by comparing with a single viewer's visible subset. Retry transaction conflicts at the host boundary.
