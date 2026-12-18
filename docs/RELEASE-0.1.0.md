# 0.1.0 candidate review

**Ready for gem release review.** The package adds viewer-scoped review policies and PostgreSQL storage for assertions, evidence, questions, citations and decisions. Use the [public contract](API.md), [host requirements](HOST.md) and [installation and migration guide](RELEASING.md). See the [changelog](../CHANGELOG.md) for the complete feature list.

## Compatibility and limits

- Ruby 4.0+, pglpg 0.5.x, pglpg-statements 0.1.x, Active Record 8.1+ and pg 1.5+ via core. Graph storage uses PostgreSQL 18+. No Rails dependency. The clean consumer pins both companion packages at 0.1.0 and pglpg at 0.5.0. The consumer downloads [Statements 0.1.0](https://rubygems.org/gems/pglpg-statements/versions/0.1.0) and [core 0.5.0](https://rubygems.org/gems/pglpg/versions/0.5.0) from RubyGems and checks their release digests.
- The graph uses ordinary nodes, directed edges, keys and properties. Statement identity, evidence attribution, project access and acceptance are companion and host conventions. The gem does not implement general reasoning, establish source authenticity, assess legal or accounting compliance, or authorize publication.
- The examples use synthetic data. Projects supply their own visibility, retention, capture, redaction, audit and access-revision policies. A recorded supporting citation can establish which passage a reviewer selected. It cannot establish that a source is correct. A source report is distinct from a pinned passage.
- This candidate requires no new core operations. Keep [the direct index for graph exploration](https://github.com/valamonai/pglpg/pull/31) where the host maintains one synchronously. Assess any generic import API separately.

## Portability and integrity

| Check | Evidence |
| --- | --- |
| Historical research | [Manuscript example](../examples/historical_research.rb) uses a multi-valued entity relation. An incomplete selection fails atomically. Two individually attributed contributors survive reprojection and pointer rebuild. A mapped Julian date retains its absolute day, source literal, claim and supporting citation. |
| Financial reporting | [Filing example](../examples/financial_reporting.rb) normalizes units and groups by year. Two equivalent reports share one candidate. A restricted restatement replaces one annual result without exposing the superseded figure to a lower-clearance reader. |
| Isolation | Both examples verify indexed IDs and counts against live reads. The suite denies wrong-project access and distinguishes recording from resolving. Runtime examples use installed gems without Rails or RSpec. |
| Persistence | The upgrade test adds nullable observation times to an existing synthetic assertion table. Identity, recording time and retry behavior survive. Other specs cover immutable records, stale tokens, missing support, withdrawn versions, transactional audits and replay. |
| Concurrency | Eight dedicated tests cover canonical reuse, overlapping retries, conflicting source mappings, shared questions, references and citations, and reviewer or ingestion races. |
| Package | CI builds and checks the archive, then reruns the full suite and examples in an isolated consumer. The only local package is Knowledge. |

## Performance measurements and follow-up work

Local candidate checks used Ruby 4.0.6, Active Record 8.1.4.1, pg 1.7.0 and PostgreSQL 18.6. Ten matches yielded 400 measured assertion writes per representation. Both representations preserved provenance. The keyed-edge write took 4.46 ms at P95. For 800 questions across two audiences, 25 fully loaded questions took up to 39.64 ms and a count up to 0.58 ms at P95 over 20 samples. With 52 decisions on one question, a current lookup took 7.11 ms and full history took 19.45 ms at P95. See [the larger index run](QUEUE_BENCHMARK.md), [view benchmark](VIEWS.md#measure-a-complete-lookup) and [representation study](PROJECTIONS.md). Different fixtures and authorization costs prevent direct comparison with rendered pages.

The owners below will track outstanding performance work separately from gem publication. End-to-end figures come from the separate synthetic host rehearsal. The host workload includes work outside the gem. All figures are milliseconds at P95.

| Operation | Budget | Measured | Owner and action |
| --- | ---: | ---: | --- |
| First rendered page, 25 rows | <200 | 8634 | Host and Knowledge maintainers. Batch authorized evidence and page reads, then retest the rendered path. |
| Rendered detail | <200 | 2646 | Host maintainer. Remove per-source attachment queries and rerun at 5, 50 and 500 reports. |
| Pending count | <100 | 2143 host, 27–29 indexed | Host maintainer. Validate permission invalidation and refresh costs before adopting the index. |
| Accept / replace | <300 each | 527 / 464 | Host maintainer. Profile the locked submission and citation checks before changing the transaction. |
| Process eight assertions | <500 | 11 | Host maintainer. Retain the passing control and repeat after any adapter change. |
| Two logical hops | <500 | 291 capped, 544 complete | Knowledge maintainer. The batched reader passed the shared-venue retest below. Keep the direct index until the host verifies equivalent results. |

The original index took substantial time to populate. The larger integration rehearsal measured 229–243 seconds per audience. Keep warm query costs separate from refresh costs. Correctness and authorization failures in the gem still block release. Hosts opt in to batched reads. The candidate leaves existing projections in place and provides no bulk write API.

## Candidate retest on 2026-12-18

**Host adoption remains on hold.** Dedicated hardware verification, operational recovery tests and host performance improvements are follow-up work. They do not block publication of the standalone gem. The following synthetic checks ran on a shared workstation with Ruby 4.0.10 and PostgreSQL 18.6. The end-to-end measurements above remain open wherever the application missed its budget. No timing exception has been approved.

### Accepted facts

The [batched reader](ACCEPTED_FACTS.md) followed two logical hops through a shared venue. Each case ran 20 times. The benchmark checks the ordered visible matches and overflow flag. The 500-result ceiling exceeded every group size, so those columns include every visible match.

| Group | Access | Visible matches | First 49, P95 ms | Complete, P95 ms |
| ---: | --- | ---: | ---: | ---: |
| 100 | Full | 100 | 88.49 | 91.40 |
| 100 | Restricted | 80 | 71.96 | 75.39 |
| 266 | Full | 266 | 109.09 | 234.89 |
| 266 | Restricted | 213 | 106.81 | 192.15 |

To repeat the trial, set `PGLPG_KNOWLEDGE_BENCH_DATABASE_URL` to a disposable benchmark database and run the following from the checkout.

```sh
BATCH_ONLY=1 GROUPS_K12=100,266 SAMPLES=20 bundle exec ruby bench/accepted_facts.rb
```

### Remaining integration work

The host's experimental queue completed eight builds of 80,000 questions per viewer in 57.58–129.76 seconds each. The largest sampled allocation averaged 158.58 MiB per viewer against a 160 MiB budget. These figures include host optimizations outside the gem. Repeat the storage and churn checks on dedicated hardware before adoption.

With 336 outstanding changes, the slower of two viewers saw 4.02 ms P95 for the third 25-row page. The last page reached 311.50 ms and a single-result text search reached 350.29 ms against a 100 ms budget. The host maintainer should verify deep offsets and sparse searches under changing grants. Retain the existing reader until the host team verifies operational recovery and approves adoption after reviewing the dedicated measurements and open performance gaps. No exception can waive a correctness or authorization failure.
