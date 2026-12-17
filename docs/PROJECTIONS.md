# Comparing assertion projections

The default stores a single keyed link from source revision to canonical claim. The alternative stores an assertion node with a key and two links, one to each endpoint. Both keep the same append-only PostgreSQL records, actor information, field paths, extraction metadata and audit events.

## Reproduce

From a development checkout, set `PGLPG_KNOWLEDGE_BENCH_DATABASE_URL` to a dedicated PostgreSQL 18 database whose role can create schemas. Run `MATCHES=100 bundle exec ruby bench/assertions.rb`. The script creates a random schema per layout, commits each observation and removes its own schema when finished. CI runs a one-match smoke test with no timing threshold.

The synthetic tournament has five source revisions per match and eight observations per revision across two teams and four periods. The last revision is restricted and gives a different count in one slot. Each match produces nine canonical claims and 40 assertions. The first match warms each layout. Each measured operation has 4,000 samples from 100 additional matches. Full reads use a deterministic shuffle with seed 41. Restricted reads follow insertion order. The fixture checks every returned snapshot, claim reuse and visibility. Cross-layout comparisons omit physical claim IDs and wall-clock creation times.

## Local measurements

One client on Apple silicon, Ruby 4.0.6, Active Record 8.1.4.1, pg 1.7.0, PostgreSQL 18.6, pglpg 0.5.0 and the pinned Statements development snapshot. PostgreSQL used 128 MB shared buffers with fsync and synchronous commit enabled. The keyed-edge run preceded the assertion-node run. No cache flush occurred between them. Numbers are milliseconds per call. SQL event maxima include transaction and savepoint management and exclude schema and cached events.

| Operation | Edge median | Edge P95 | Node median | Node P95 | Max SQL events, edge / node |
| --- | ---: | ---: | ---: | ---: | ---: |
| Record one assertion and commit | 2.894 | 3.767 | 3.580 | 4.484 | 75 / 81 |
| Read one assertion by logical ID | 1.548 | 1.817 | 1.777 | 2.142 | 37 / 37 |
| Read as a restricted viewer | 1.549 | 1.897 | 1.755 | 2.123 | 37 / 37 |

Both layouts returned the same provenance. The restricted viewer could read 3,200 of the 4,000 measured assertions in each. Storage includes the warm-up match, 4,040 immutable assertion rows, 4,040 audit rows and all four tables' indexes. Totals use PostgreSQL relation sizes including associated storage. Index bytes are included in total bytes.

| Measure | Keyed edges | Assertion nodes |
| --- | ---: | ---: |
| Graph nodes | 1,717 | 5,757 |
| Graph edges | 5,858 | 9,898 |
| Graph elements | 7,575 | 15,655 |
| Index bytes | 2,580,480 | 3,293,184 |
| Total bytes | 6,676,480 | 8,273,920 |

The keyed layout used 51.6% fewer graph elements and 19.3% less total storage in this run. The ratio depends on claim reuse and surrounding graph structure. This fixture does not establish a universal reduction. Page allocation and background maintenance can change observed relation sizes. Single-record calls include several visibility checks. Queue queries and production throughput require separate measurements.
