# Read accepted facts in batches

Use `session.accepted_facts` when several subjects share a property or you already have a list of question IDs. Each result is the same [AcceptedFact](VIEWS.md#read-an-answer) as in a current single-subject view. It includes the typed statement, effective resolution, original assertions for that answer and the selected citations for it.

```ruby
page = session.accepted_facts(subjects: matches, property: :played_at,
                              object: venue, limit: 49)
page.facts.each { |fact| p [fact.subject, fact.value, fact.citations.map(&:id)] }
puts "More matches share this venue" if page.overflow?

facts = session.accepted_facts(question_ids: ids, limit: 100).facts
facts.each { |fact| p [fact.question_id, fact.property, fact.value, fact.qualifiers] }
```

For example, start with the accepted venue for one match and collect possible peers through the reverse object and subject links. A peer may still be waiting for review or may have moved to a different venue. Pass the complete candidate set and the original venue to the reader. When a traversal permits 50 nodes and the venue uses one slot, ask for 49 answers. The [two-hop benchmark](https://github.com/valamonai/pglpg-knowledge/blob/master/bench/accepted_facts.rb) does this for one venue per match.

## Contract

- Supply **one selector**. Use an array of same-graph subject node refs with a property symbol, or an array of `Pglpg::Knowledge::QuestionId` values. Empty arrays return an empty page. Each array can contain at most 500 entries before deduplication.
- The first occurrence of each identifier determines its position. Within each subject, questions follow UUID order across qualifier scopes. Within a question, accepted values keep the single-view order. Several answers can belong to one subject or question.
- Omit `object:` to include entity and scalar answers. A same-graph object node filters by the effective value after verification. It cannot resurrect a prior answer. Scalar answers retain typed values and qualifiers.
- `limit:` defaults to 50 and accepts integers from 1 to 500. The frozen `page.facts` array counts answers. `page.overflow?` is true only after finding another authorized matching answer. A hidden record, pending question without a standing acceptance, revoked answer or missing citation cannot create overflow.
- Overflow applies only to the supplied inputs. It cannot detect a truncated upstream traversal. Check the frontier separately, as in the benchmark. For a larger export, divide inputs into disjoint, ordered groups. Split groups again on overflow. For one subject with many scopes, use question IDs or the complete single view. There is no continuation token.
- For candidates, conflicts, full history and point-in-time answers, keep using [single views](VIEWS.md). The [runnable example](../examples/views.rb) checks a venue replacement and a qualified count in one read.

## Authorization and compatibility

The reader uses the PostgreSQL question, assertion, citation, reference and resolution stores already required for current decision views. The same viewer, project and identity domain apply throughout. It runs uncached in a repeatable-read transaction. If you wrap the read or combine several calls into one snapshot, use repeatable read or serializable on the graph connection. A weaker outer transaction raises `Pglpg::Knowledge::AdapterError`. All host callbacks must see that same snapshot or provide equivalent consistency. PostgreSQL cannot freeze an external permissions service.

The reader starts from the global latest decision and effective acceptance for each question. Both must pass current grants and actor, project and graph checks. It verifies the considered inputs, their provenance, canonical statements and qualifier paths, and each selected citation with its current material version. If a required check fails, that answer is withheld. A dispute can leave a standing acceptance in place. A hidden replacement cannot expose the previous acceptance. Each call starts fresh. A concurrent grant withdrawal takes effect on the next snapshot.

Questions and decision lookups use batches of 50. For the built-in keyed assertion edges, repeated entity objects can share a verified Statements query. Only one such reverse lookup is retained across batches, up to the smaller of 500 and the graph row limit. A lookup miss uses individual verification. Distinct objects, scalar values, historical inputs, redirects and custom projections can also need individual reads. A projection with only `endpoints` keeps the single-assertion path. No schema change, migration, new index, core API or direct graph projection is required.

The bounds cover supplied identifiers and returned facts. They do not cap all database work. A subject can have many scopes, assertions or competing claims. A reverse lookup can inspect other visible statements at the same object. Dense groups, low graph row limits, per-item host callbacks and many distinct values can all increase work. Measure the actual host policy and fan-out before changing a production reader.

## Reproduce the measurements

Use a dedicated disposable PostgreSQL 18 database. Run from the source checkout. The script creates and drops a private schema.

```sh
export PGLPG_KNOWLEDGE_BENCH_DATABASE_URL=postgresql:///knowledge_bench
SAMPLES=20 GROUPS_K12=10,25,50,100,266 bundle exec ruby bench/accepted_facts.rb > accepted.json
```

This repeats the [original venue groups](https://github.com/valamonai/pglpg/blob/7aa9056f4058f42a3a1fe4642d944366cd076f64/bench/companions/k12/views.rb) with the current companion and released dependencies. It adds a 266-match group at the fan-out of the separate graph hub experiment. Every group has two additional candidates, one pending and one superseded. The restricted viewer loses access to every fifth source. Each timed run starts at one match, reads its venue, discovers peers and verifies complete answers. Both methods check ordered subjects, venue, selected evidence presence and overflow against the seeded result. The contract suite separately compares full fact objects with single-view replay.

### Local two-hop results

Ruby 4.0.6, Active Record 8.1.4.1, PostgreSQL 18.6, pglpg 0.5.0, pglpg-statements 0.1.0, Apple M5 Pro. One warmup per case, then 20 reads with the ORM query cache disabled. Each pair shows **single-view replay / batch**. SQL is the largest count of uncached calls in a sample, including statement timeout controls and excluding schema and transaction events. Throughput is sequential complete reads per second.

| Matches | Access | Fact cap | Returned | P95 ms | SQL calls | Reads/s |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 10 | Full | All | 10 | 67.73 / 26.13 | 837 / 160 | 15.03 / 49.87 |
| 10 | Restricted | All | 8 | 56.23 / 24.36 | 693 / 160 | 18.22 / 53.83 |
| 25 | Full | All | 25 | 159.17 / 29.69 | 1917 / 160 | 6.56 / 40.66 |
| 25 | Restricted | All | 20 | 123.72 / 28.89 | 1557 / 160 | 8.17 / 43.76 |
| 50 | Full | 49 | 49 + more | 299.87 / 46.11 | 3717 / 215 | 3.39 / 25.03 |
| 50 | Full | All | 50 | 297.71 / 51.01 | 3717 / 215 | 3.37 / 25.11 |
| 50 | Restricted | 49 | 40 | 241.41 / 35.06 | 2997 / 160 | 4.2 / 31.92 |
| 50 | Restricted | All | 40 | 241.77 / 33.4 | 2997 / 160 | 4.19 / 32.67 |
| 100 | Full | 49 | 49 + more | 305 / 111.08 | 3717 / 215 | 3.32 / 11 |
| 100 | Full | All | 100 | 592.54 / 121.88 | 7317 / 270 | 1.7 / 9.61 |
| 100 | Restricted | 49 | 49 + more | 301.63 / 97.68 | 3717 / 215 | 3.34 / 12.93 |
| 100 | Restricted | All | 80 | 476.16 / 128.52 | 5877 / 215 | 2.11 / 12.03 |
| 266 | Full | 49 | 49 + more | 316.8 / 183.68 | 3717 / 231 | 3.26 / 6.55 |
| 266 | Full | All | 266 | 1574.25 / 392.8 | 19269 / 451 | 0.64 / 2.87 |
| 266 | Restricted | 49 | 49 + more | 309.25 / 170.41 | 3717 / 223 | 3.31 / 7.83 |
| 266 | Restricted | All | 213 | 1234.33 / 307.32 | 15453 / 388 | 0.82 / 3.76 |

The largest full read dropped from 19,269 SQL calls to 451. Of those, 12,045 and 279 respectively were statement timeout controls. Full-access calls stayed flat from 10 to 25 matches, then rose with chunks of 50 question rows and graph pages. The pending and superseded candidates can push a group across a chunk boundary. The 49-answer probe can stop further question batches but still pays for initial frontier discovery and shared object verification.

The combined fixture occupied 5,840,896 bytes including indexes and auxiliary storage. Process RSS went from 68,800 to 89,376 KiB across all groups. During the full 266-match batch it went from 80,768 to 84,208 KiB. These are before and after readings for the entire process. Peak memory and per-query allocations were not measured.

The JSON contains the samples and estimated plan shapes for distinct captured `SELECT … IN (…)` queries on the last group. For each viewer the 29 plans showed 18 sequential scans, nine bitmap heap scans and two ordinary index scans on relations. The fixture is small and many reads cover a substantial fraction of a table. These measurements do not justify an additional index. Recheck the plans with representative data before choosing one.

All measured batch cases finished below the 500 ms P95 target on this local fixture. Treat that result as a check on shared-venue reads. The benchmark does not measure a production adapter, a million-edge graph or a physical traversal with independent node and edge limits.
