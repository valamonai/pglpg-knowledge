# Preparing and installing pglpg-knowledge

See the [candidate review](RELEASE-0.1.0.md), [changelog](../CHANGELOG.md) and [public API](API.md). Before 1.0, reserve patch releases for compatible fixes. Changing storage, the minimum dependency versions or the public contract requires a minor release and migration instructions.

## Clean installation check

Use Ruby 4.0+, PostgreSQL 18+, network access to RubyGems and two fresh disposable databases. Run these commands from a clean checkout. The suite creates and drops tables and includes concurrent transactions. Reserve a third database for benchmarks. The script builds and checks the package without tagging or publishing it.

```sh
createdb knowledge_test
createdb knowledge_consumer_test
bundle install
PGLPG_KNOWLEDGE_DATABASE_URL=postgresql:///knowledge_test bundle exec rspec --order random
PGLPG_KNOWLEDGE_DATABASE_URL=postgresql:///knowledge_consumer_test script/check-package
```

The source checkout uses the gemspec's supported dependency ranges. The isolated consumer starts with only the freshly built Knowledge gem. It fetches pglpg 0.6.0 and [pglpg-statements 0.2.0](https://rubygems.org/gems/pglpg-statements/versions/0.2.0) from RubyGems and checks their SHA-256 digests against the reviewed releases. When raising a minimum version, review the release tag and registry digest together and update the consumer pins and hashes.

The verifier checks the manifest against tracked paths, dependencies, MFA metadata and the package checksum. It keeps the same Ruby interpreter, requires both entry points, runs the installed examples without Rails, installs RSpec separately and runs the copied suite against the installed library and examples. An empty or pending suite fails the check. The outputs in `pkg/` include the archive, SHA-256 file and installed test report.

## Integrating a host

1. Define a versioned Statements vocabulary and review rules. Choose a stable identity domain. Retain old definitions for replay. Separate comparison scope from statement identity and provenance. Use the [API](API.md) and [policies](POLICIES.md) as the contract.
2. Install the graph and [assertions](ASSERTIONS.md) on one connection. Use a unique keyed assertion edge for the projection. The durable source assertion carries its original revision, field references, times and mapping. Keep one canonical claim across equivalent inputs. Check [projection alternatives](PROJECTIONS.md) before changing representation.
3. Install [questions](QUESTIONS.md), [material versions and references](REFERENCES.md), [citations](CITATIONS.md), [decisions](DECISIONS.md) and optionally the [queue](QUEUE.md). The [portable host](../examples/portable_host.rb) demonstrates the order. Use host-owned migrations and retain triggers, functions, keys and indexes in schema dumps. The example's in-memory catalogs and signing secret are for one isolated run.
4. Bind an authorized session to each viewer and project. Keep the graph, ledger, queue and audit on one transaction boundary. Use durable material and actor directories. Scope every count, search, page and graph hop. Rotate the queue access revision with access and policy changes, invalidate stale audiences and verify against live reads. Leave indexing off if that guarantee is unavailable.
5. For existing development tables apply the [observation-time migration](VIEWS.md#upgrade-an-existing-host) before enabling new readers. Leave unknown times null. Refresh the schema cache and prepared statements on existing connections after changing the row shape. A host changing its comparison scope needs an explicit mapping for old question IDs and historical answers. Reconcile ambiguous cases individually.
6. For pre-release development records that mapped historical calendar dates, check each mapped day against its original source before backfill. Earlier Statements builds could lose the calendar reform setting. The [released codec](https://github.com/valamonai/pglpg-statements/blob/v0.1.0/docs/VALUES.md) preserves the absolute day for new writes. It cannot recover the original mapping from an ambiguous stored date.
7. Test a repeatable migration on an isolated copy. Resolve actors and pin exact source and material versions. Report missing or inaccessible inputs. Require renewed review when historical support cannot be verified. Retain original history. Never attach an approval to every newly split scope or fall back to an older answer when the effective decision is hidden.
8. Rebuild and compare question membership, latest and effective decision pointers, citations and projections for all grants. Check IDs, page order, hidden inputs, retries and rollback. Preserve independently owned edges. Roll back to the authoritative host readers if any comparison fails. Keep the original records and audit trail while investigating. Do not replay external deliveries.

## Standalone gem release checklist

- Verify the dated changelog, compatibility matrix, independent examples, package and checks in a clean consumer. Review visibility, replay, rollback, concurrent imports and conflicts with the maintainers. Resolve correctness and authorization regressions before release.
- Record the exact released dependency versions and archive hashes verified by the consumer. Compare the package with the reviewed candidate.
- After approval and a green merge, tag the reviewed merge with an annotated version tag. Rebuild from that tag using the same Ruby and RubyGems versions and timestamp. Compare the package digest before the maintainer publishes using MFA. Verify the registry checksum, reinstall both published gems in a fresh consumer and create the matching GitHub release. Never reuse a published tag or overwrite a released version.

## Host adoption

Publishing the gem leaves the host's reader, projections and deployment unchanged. Track dedicated-host load tests, storage and recovery checks, and remaining performance work in the [integration follow-ups](RELEASE-0.1.0.md#remaining-integration-work). Require a separate host adoption decision before switching readers.
