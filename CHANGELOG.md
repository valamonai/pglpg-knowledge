# Changelog

## 0.3.0.pre.19 (2026-12-25)

Index verified single-contribution scalar paths for repeatable queue scans.
Reapply the viewer's source, subject, policy and version scopes on read and
leave uncertain questions for native review. Build packed queue snapshots and
classification maps directly from the index, and allow an optional native
supplement for unresolved single-contribution acceptances. Coordinate
same-audience checkpoint rebuilds with a session-scoped advisory lock.

## 0.3.0.pre.18 (2026-12-25)

Pack ordered UUID snapshots and dictionary-encode UUID classifications in
queue checkpoints. Restore packed checkpoints without allocating per-row
objects. Keep legacy JSON checkpoints readable.

## 0.3.0.pre.17 (2026-12-25)

Stage large, already-authorized reference sets in a transaction-local
relation for single-acceptance scans. Analyze the relation so PostgreSQL
can estimate its size. Treat matching attachments and providers as
existence checks to avoid multiplying results.

## 0.3.0.pre.16 (2026-12-25)

Verify pinned material versions in bounded, viewer-scoped batches. Reuse
complete results when the host can verify that the authoritative availability
generation is current. Check live when a proof is unavailable and withhold
stale results when the generation changes during verification.

## 0.3.0.pre.15 (2026-12-24)

Retain normalized ID strings in queue snapshots and construct typed
identifiers on demand for pages and navigation. Freeze classification
values when restoring a checkpoint.

## 0.3.0.pre.14 (2026-12-24)

Prefer point lookups inside the journal append function even when the
table was empty at planning time. Keep these settings local to the call.

## 0.3.0.pre.13 (2026-12-24)

Use a direct lookup for the current change batch and update the tuple
held by its writer. Refresh the append function in place on an existing
journal without replacing its history or cursor.

## 0.3.0.pre.12 (2026-12-24)

Limit material supply checks to the authorized sources named by the
citations being read. Preserve the complete set of competing assertions
for candidate and provenance checks.

## 0.3.0.pre.11 (2026-12-24)

Add single-acceptance verification, calendar-day indexing and recovery of
missing scalar witnesses. Limit provenance reads to relevant sources.
Allow cooperating hosts to share authorization reads and transaction
boundaries and bind new contributions without a redundant update.

## 0.3.0.pre.10 (2026-12-24)

Add revision-bound PostgreSQL queue checkpoints and authorized scalar support scans. Batch verification for default PostgreSQL assertion writes, reuse scoped review inputs and avoid redundant locks for newly inserted questions. Add an optional host callback for review rows.

## 0.3.0.pre.9 (2026-12-23)

Add batched private graph identity lookups, optional bounded retention, nonblocking journal invalidation and first-write cursor creation after schema-only restores. Reinstall disposable journals to use the new schema.

## 0.3.0.pre.8 (2026-12-23)

Add optional PostgreSQL change batches for incremental snapshot refresh. Reuse graph references within authorized reads and reduce allocations during locked review and resolution.

## 0.3.0.pre.7 (2026-12-23)

Reuse freshly inserted assertion, contribution and question rows in PostgreSQL. Preserve scoped reads, retry lookups and locks for existing contributions.

## 0.3.0.pre.6 (2026-12-23)

Read eligible contributions and their scoped membership keys in one query.

## 0.3.0.pre.5 (2026-12-23)

Allow a bounded immutable handoff of verified draft inputs to an independently authorized submission.

## 0.3.0.pre.4 (2026-12-23)

Look up lock suppliers by resolution ID before comparing historical assertions to current membership.

## 0.3.0.pre.3 (2026-12-23)

Refresh affected queue IDs and batch review locks, history and decision inputs. Add opt-in scoped graph reads, verified input reuse and a locked comparison callback. No library schema changes.

## 0.3.0.pre.2 (2026-12-23)

Batch canonical graph verification, visible review questions, history and assessments within a single read. No schema changes.

## 0.3.0.pre.1 (2026-12-23)

Add observation metadata, individual assertion assessments and ordered decision evidence. Use the matching Statements prerelease and fresh PostgreSQL stores.

## 0.2.0 (2026-12-18)

Add `Session#record_many` for recording multiple assertions from one source revision. Requires pglpg 0.6.x and pglpg-statements 0.2.x. No schema migration is required.

## 0.1.0 (2026-12-18)

First release candidate for Ruby 4.0+, pglpg 0.5.x and pglpg-statements 0.1.x. PostgreSQL adapters require PostgreSQL 18+. Review [installation and migration](docs/RELEASING.md) before adopting the candidate.

- Demonstrate evidence-backed, indexed decisions in [historical research](examples/historical_research.rb) and [financial reporting](examples/financial_reporting.rb) without Rails.
- Verify the published minimum versions of both dependencies from RubyGems and run all examples and the complete suite against the installed package.
- Recheck historical calendar mappings written with pre-release Statements builds against their sources before backfill. See the [migration instructions](docs/RELEASING.md#integrating-a-host).

- Add [batched current facts](docs/ACCEPTED_FACTS.md) through `session.accepted_facts`. Read up to 500 subjects or question IDs with verified evidence, optional object filtering and an authorized overflow check. Requires an existing PostgreSQL decision store and repeatable read or stronger isolation. No migration required.
- Add opt-in [review after retirement](docs/RETIREMENT.md) with `session.review_after_retirement` and `session.resolve_after_retirement`. Require a separate grant, exact historical evidence, current cited support and a transactional audit for each new decision.
- Recheck host provenance for every considered input before showing a decision, including [retired revisions](docs/DECISIONS.md#when-a-cited-revision-retires). Withhold unverifiable decisions across live reviews, indexed questions and history.
- Add [knowledge views](docs/VIEWS.md) for current candidates, conflicts, accepted facts and decision history. Preserve original claims, qualifiers and selected evidence under current permissions. Batch resolution reads and graph verification.
- Store optional event and observation times on assertions and expose recording and decision times. Existing hosts must [add two nullable columns](docs/VIEWS.md#upgrade-an-existing-host).

- Add the optional [PostgresQueue](docs/QUEUE.md) and `session.refresh_queue!` to index authorized questions. Recheck new and changed questions before pagination.
- Add `questions.reviewed`, `conflicting`, `for_property`, `for_project`, `search`, `order`, `ids` and `summary`. For example, `session.questions.pending.for_subject(match).page(1).per(25).ids` returns the first page of visible pending IDs.
- Include a [queue example](examples/queue.rb) and [measurements for 80,000 questions](docs/QUEUE_BENCHMARK.md).

- Trace [source provenance](docs/PROVENANCE.md) across quotations, derivations, revisions and primary sources with bounded, permission-aware graph reads.
- Distinguish reports, publications, primary sources and assessed independence. Find which claims and decisions depend on a withdrawn version in the [interview example](examples/provenance.rb).

- Record immutable [review decisions](docs/DECISIONS.md) with the exact assertions considered and citations selected. Check the review token and policy under the question lock.
- Track the latest decision and the standing answer independently. Replay ordered history to repair both pointers. Include a [curator example](examples/decisions.rb).

- Add [claim-specific citations](docs/CITATIONS.md) through `session.cite`, `session.citation` and `session.citations_for`. Validate selected support against the current authorized evidence path.
- Record reviewer identity, time and the supplying assertion. Count distinct visible passages per question and candidate.
- Keep optional `suggest_citation` drafts separate from confirmed citations. Require explicit `confirm_citation` by a different authorized reviewer.
- Add [versioned material and reusable references](docs/REFERENCES.md) through `session.locate`, `session.reference` and `session.references_for`.
- Distinguish a live URL from an immutable file or timed capture. Select a whole item, page, paragraph, quote, text range, image region or media interval.
- Store protected selectors separately from graph keys and recheck version and passage visibility on lookup.
- Add optional `PostgresQuestions` with stable question IDs, current claim memberships and transactional replay via `session.reproject(id)`.
- Return visible candidates, independent report, source and evidence counts, conflicts and standing answers through `session.questions`. Reopen reviewed questions on new disagreement.
- Include a runnable [five-scorecard example](examples/questions.rb) and [host integration guide](docs/QUESTIONS.md).
- Record immutable source assertions, canonical claims and keyed graph links in one transaction through an optional PostgreSQL store.
- Look up assertion snapshots by stable ID, resolve authorized redirects and restore missing projections. Add a comparison with assertion nodes.
- Add stage-specific constraints with structured warnings and errors, scope-aware comparison and effective answer cardinality.
- Check selected support against the full statement key through an optional authorized citation adapter.
- Define single-choice and multiple-choice review rules against versioned statement properties.
- Bind viewer-scoped host adapters for permissions, batch reads, transactions, audit and question queries.
- Expose typed assertion and question IDs, domain-scoped identity and comparison keys, and immutable query filters.
- Include collection and tournament examples.
