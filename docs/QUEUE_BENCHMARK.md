# Review queue benchmark

The `bench/queue.rb` driver measures a warm Ruby session on PostgreSQL. It returns typed question IDs, complete visible questions with their candidates and assertion IDs, and a pending count. Timing excludes HTTP, HTML, source file retrieval, initial projection building and concurrent writes.

## Reproduce

Use a dedicated local PostgreSQL 18 database with `PGLPG_KNOWLEDGE_BENCH_DATABASE_URL` set. Run the following commands from a source checkout.

```sh
MATCHES=10 SAMPLES=2 bundle exec ruby bench/queue.rb
MATCHES=10000 SAMPLES=20 bundle exec ruby bench/queue.rb > queue.json
```

The script creates and removes its own schema. It reports samples, nearest-rank P95, median, SQL counts and PostgreSQL plans with buffers. Allow several minutes for the full build. Each run checks both permission levels against the live reader on the first page, verifies ID, detail and aggregate parity, and rejects a viewer without project access.

## Workload

The deterministic scorecard fixture in `bench/queue_fixture.rb` uses 10,000 matches, 50,000 reports, 400,000 assertions, 90,000 canonical claims and 80,000 questions. Each match has seven scoped counts and a venue. One count per match has a competing claim. Every 25th report is restricted, hiding 2,000 competing reports from a reader. Each tenth match has a retired card with its original assertions retained. A host decision snapshot marks one question reviewed. The decision-history and citation checks run separately in the integration suite.

Both viewers saw 79,999 pending questions. The administrator saw 10,000 conflicting questions and the reader saw 8,000. Both views returned the same first 25 question IDs as a fresh eligibility computation for that viewer.

## Local results

Ruby 4.0.6, PostgreSQL 18.6, 128 MB shared buffers, 4 MB work memory, fsync and synchronous commit enabled. The client used a local socket and a warm database. Each operation had one warm-up followed by 20 sequential samples. The provisional P95 limits were 200 ms for a page and 100 ms for a count.

| Viewer | Read | Median ms | P95 ms | Maximum SQL calls |
| --- | --- | ---: | ---: | ---: |
| Administrator | 25 IDs | 10.43 | 11.04 | 3 |
| Administrator | 25 full questions | 105.01 | 113.61 | 475 |
| Administrator | Pending count | 15.58 | 16.13 | 3 |
| Reader | 25 IDs | 10.13 | 10.68 | 3 |
| Reader | 25 full questions | 103.52 | 113.59 | 475 |
| Reader | Pending count | 15.70 | 16.79 | 3 |

The full page used 124 data queries and 351 calls to manage per-read statement timeouts. SQL totals exclude schema, transaction and cached events. The 80-question smoke fixture used the same query counts for this page shape. This bound depends on the number of distinct claims and visible graph paths in the page. A remote database or a page with many alternatives can be substantially slower. Batching canonical statement lookups and managing timeouts across a bounded batch would address the remaining round trips.

## Index and maintenance costs

The full run loaded the fixture in 23.5 seconds. Two initial projection builds ran concurrently in separate connections for this measurement. They took 262.3 and 262.0 seconds, respectively. The standalone driver builds them sequentially for easier comparisons. The projection occupied 122.6 MiB including indexes across both audiences. Each distinct authorization partition adds storage. Prime active audiences before directing high-volume reads to them.

The measured plan used a parallel hash anti-join to detect outdated versions. PostgreSQL used an index-only scan of the question domain and compared it with the audience entries. This check took about 10 ms. Page selection used the pending index with an index-only scan and a limit of 25. The count used a parallel aggregate over the projection. The version comparison and aggregate still scale with the number of questions. Neither reconstructs assertion groups on a fully refreshed count. After a burst of writes, refresh the changed entries to reduce live work on subsequent reads.
