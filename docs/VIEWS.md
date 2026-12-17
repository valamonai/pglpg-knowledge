# Knowledge views

Which venue did the reviewer accept, and which page supported that choice? The [match example](../examples/views.rb) follows the correction from Cedar Hill to Oak Park. Run `bundle exec ruby examples/views.rb` with `PGLPG_KNOWLEDGE_DATABASE_URL` pointing at an empty disposable database.

For current answers across several subjects or questions, see [batched accepted facts](ACCEPTED_FACTS.md). That reader can filter by the accepted object and probe for another visible result under the same snapshot.

## Read an answer

```ruby
venues = session.views(subject: match, property: :played_at)
venues.accepted.each do |fact|
  puts context.find(fact.value)[:name]
  puts fact.resolution.decided_at
  fact.citations.each do |citation|
    p [citation.stance, citation.reference.material.id, citation.reference.selector]
  end
end

counts = session.views(subject: match, property: :injury_count)
counts.accepted.each do |fact|
  p [fact.question_id, fact.qualifiers, fact.value.amount, fact.value.unit]
end
```

Each query starts with the [indexed question identity](QUESTIONS.md). Supply a node ref from the session graph and a property symbol, or select a single scope with `session.views(question_id: id)` and a typed `QuestionId`. Each read returns a frozen array. An empty result means the reader has no visible result for that query. A lost project grant raises `AccessDenied`.

An `AcceptedFact` exposes the question ID, original canonical claim ref, typed statement, assertions for that claim considered at acceptance, selected citations attributed to it, and effective resolution. The resolution identifies the complete decision, including the assertions for competing answers. A citation can point to material supplied by a rival report. Inspect its `supplied_by`, `source_revision` and `stance`.

For an entity, `fact.entity?` is true and `fact.value` is the object node ref. The host can draw a direct arrow from `fact.subject` to `fact.value` labeled with `fact.property`. No graph write occurs. A quantity retains its typed amount and unit. Both kinds preserve all qualifiers. A match can have five injuries recorded for one team in one period and three in another. These are separate answers. Display the team and period with each value. An unrestricted total would require its own claim.

## Inspect alternatives

| Read | Result |
| --- | --- |
| `venues.candidates` | Every visible current claim, its statement, contributing assertions and visible confirmed citations. A pending claim may have none. |
| `venues.conflicts` | Pairs of visible candidates named `left` and `right` within a single question. |
| `venues.reviews` | One snapshot per question containing `question`, `candidates`, `conflicts`, `latest`, `effective` and `accepted`. |
| `venues.accepted` | One fact per selected claim of each visible standing decision. |
| `venues.history` | Decision snapshots grouped by question ID and ordered within each question by event position. |

Call `reviews` once if a screen needs consistent candidates and answers. New reports and citations can change today's review without changing the original evidence selected by a reviewer. Use [session.review](DECISIONS.md) to obtain a token before submitting a decision.

When a [cited revision retires](DECISIONS.md#when-a-cited-revision-retires), the original acceptance may be verifiable in history even when the live answer is empty. Never use the last visible history entry as the current answer.

## Reconstruct a past decision

```ruby
previous = venues.accepted(as_of: first.decided_at)
events = venues.history(as_of: first.decided_at)
events.each { |entry| p [entry.decision.action, entry.effective&.id, entry.accepted.map(&:claim)] }
```

The cutoff includes decisions at that instant. Equal timestamps use the recorded position within the question. Each history entry contains the `decision`, its considered `candidates` with only the citations selected by that action, the `effective` acceptance at that point and the corresponding `accepted` facts. An evidence request or dispute leaves a standing answer in place. A replacement changes it. Revocation clears it.

The reader determines the actual decision and standing acceptance before checking visibility. If either required decision is inaccessible, the answer is unavailable. An earlier authorized event may still appear in history. Never infer the current answer from the last visible history entry.

Reads require the [PostgreSQL decision adapters](DECISIONS.md#install-the-postgresql-adapter) and reuse the session's project and graph policies. The reader checks source revisions, assertion mappings, provenance, decision actors, selected citations, version fingerprints and graph links under current permissions on each call. A retired report can remain readable through its original revision even after leaving current membership. Missing or inaccessible inputs suppress the affected snapshot. Keep the relevant vocabulary versions, immutable source records and graph paths available.

This history reconstructs recorded decisions. It cannot recover an unrecorded observation time, earlier permission grants, former display labels, unselected passages, or the entire set of pending candidates between decisions. A decision cutoff is independent of graph versioning. A standalone lookup uses a repeatable-read transaction. When wrapping reads in a host transaction, use a consistent isolation level on the graph connection.

## Four times

| Field | Meaning |
| --- | --- |
| `assertion.event_at` | When the reported event happened, if supplied. |
| `assertion.observed_through` | The last instant covered by this observation, if supplied. |
| `assertion.recorded_at` | When the database recorded this assertion, also available as `created_at`. |
| `resolution.decided_at` | When the database recorded the decision, also available as `created_at`. Only this time controls `as_of`. |

Supply Ruby `Time` values. Inputs and cutoffs normalize to UTC at microsecond precision. Configure the host database session and Active Record for UTC. Source times describe an assertion. Use explicit vocabulary qualifiers for periods or other restrictions that affect comparison scope.

## Upgrade an existing host

Fresh [assertion tables](ASSERTIONS.md) include both nullable columns. For an existing table, substitute its name in this host migration before deploying the reader.

```ruby
add_column :score_assertions, :event_at, :datetime, precision: 6
add_column :score_assertions, :observed_through, :datetime, precision: 6
change_column_default :score_assertions, :created_at, -> { "statement_timestamp()" }
```

Leave unknown times null. Existing recording and decision times remain unchanged. The default uses the current PostgreSQL statement time for new records, even inside a long transaction. New decisions use a direct insert with database timestamps. Keep decision authorization and audit in the host adapters. If you supply observation times, accept their keywords in `permissions.record?` as well.

## Measure a complete lookup

Run [bench/views.rb](../bench/views.rb) from the repository with a separate disposable `PGLPG_KNOWLEDGE_BENCH_DATABASE_URL`. The script creates and drops a temporary schema. Each timed read starts with the subject and property. It checks that SQL discovers questions, resolutions and citation selections and validates the returned IDs. Setup and one warmup per read are excluded. The example host uses in-memory permission directories.

```sh
HISTORY=8 SAMPLES=20 bundle exec ruby bench/views.rb
HISTORY=50 SAMPLES=20 bundle exec ruby bench/views.rb
```

Local results used Ruby 4.0.6 and PostgreSQL 18.6 on the same machine with the Active Record query cache disabled. The venue has two competing reports, an acceptance, a replacement and `HISTORY` subsequent disputes. The quantity lookup covers two distinct periods. Times are in milliseconds. The p95 uses nearest rank. SQL maxima exclude schema and transaction notifications and include the timeout statements counted in the last column.

| Read | Venue decisions | Median | p95 | Max SQL | Timeout SQL |
| --- | ---: | ---: | ---: | ---: | ---: |
| Current venue | 10 | 6.93 | 7.39 | 88 | 57 |
| Venue at first acceptance | 10 | 5.18 | 5.63 | 70 | 45 |
| Current counts | 10 | 8.25 | 8.55 | 107 | 69 |
| Venue history | 10 | 10.65 | 11.22 | 135 | 90 |
| Current venue | 52 | 6.80 | 7.22 | 88 | 57 |
| Venue at first acceptance | 52 | 5.32 | 5.84 | 70 | 45 |
| Venue history | 52 | 16.34 | 23.63 | 154 | 102 |

Current reads use the stored pointers. Historical reads replay the action sequence through the cutoff and load the required decisions in batches of 50 per question. Each distinct set of considered assertions or selected citations adds verification work. Measure your own source mix, network latency and permission callbacks before setting latency targets.
