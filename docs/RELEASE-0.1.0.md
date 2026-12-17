# 0.1.0 candidate review

**Publication is pending.** The package adds viewer-scoped review policies and PostgreSQL storage for assertions, evidence, questions, citations and decisions. Use the [public contract](API.md), [host requirements](HOST.md) and [installation and migration guide](RELEASING.md). See the [changelog](../CHANGELOG.md) for the complete feature list.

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

## Measured costs and proposed dispositions

Local candidate checks used Ruby 4.0.6, Active Record 8.1.4.1, pg 1.7.0 and PostgreSQL 18.6. Ten matches yielded 400 measured assertion writes per representation. Both representations preserved provenance. The keyed-edge write took 4.46 ms at P95. For 800 questions across two audiences, 25 fully loaded questions took up to 39.64 ms and a count up to 0.58 ms at P95 over 20 samples. With 52 decisions on one question, a current lookup took 7.11 ms and full history took 19.45 ms at P95. See [the larger index run](QUEUE_BENCHMARK.md), [view benchmark](VIEWS.md#measure-a-complete-lookup) and [representation study](PROJECTIONS.md). Different fixtures and authorization costs prevent direct comparison with rendered pages.

The following are **proposed** dispositions for maintainer review. End-to-end figures come from the separate synthetic host rehearsal. The host workload includes work outside the gem. All figures are milliseconds at P95.

| Operation | Budget | Measured | Owner and action |
| --- | ---: | ---: | --- |
| First rendered page, 25 rows | <200 | 8634 | Host and Knowledge maintainers. Batch authorized evidence and page reads, then retest the rendered path. |
| Rendered detail | <200 | 2646 | Host maintainer. Remove per-source attachment queries and rerun at 5, 50 and 500 reports. |
| Pending count | <100 | 2143 host, 27–29 indexed | Host maintainer. Validate permission invalidation and refresh costs before adopting the index. |
| Accept / replace | <300 each | 527 / 464 | Host maintainer. Profile the locked submission and citation checks before changing the transaction. |
| Process eight assertions | <500 | 11 | Host maintainer. Retain the passing control and repeat after any adapter change. |
| Two logical hops | <500 | 291 capped, 544 complete | Knowledge maintainer. Preserve the direct index. Batch multi-subject reads and verify the uncapped workload separately. |

The index takes substantial time to populate. The larger integration rehearsal measured 229–243 seconds per audience. Keep warm query costs separate from refresh costs. Authorization or correctness failures block release. Record decisions on the performance gaps before publishing. The candidate adds no automatic cutover, projection removal or bulk API.
