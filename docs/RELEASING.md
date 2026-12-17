# Preparing and installing pglpg-knowledge

See the [candidate review](RELEASE-0.1.0.md), [changelog](../CHANGELOG.md) and [public API](API.md). Before 1.0, reserve patch releases for compatible fixes. Changing storage, the minimum dependency versions or the public contract requires a minor release and migration instructions.

## Clean installation check

Use Ruby 4.0+, PostgreSQL 18+ and a fresh disposable database. Start in the source checkout. The consumer runs tests that create and drop tables, including concurrent transactions. Use a different database for benchmarks. The script only builds and checks the package. It creates no tags or registry entries.

```sh
export PGLPG_KNOWLEDGE_DATABASE_URL=postgresql:///knowledge_consumer_test
createdb knowledge_consumer_test
bundle install
bundle cache
# Until Statements 0.1.0 is published, use its reviewed gem archive.
STATEMENTS_GEM=/path/to/pglpg-statements-0.1.0.gem script/check-package --local
```

After publication, use a clean checkout without a lockfile or cached path dependencies, unset `STATEMENTS_PATH` and `STATEMENTS_GEM`, and run these commands with another empty test database.

```sh
export RELEASED_STATEMENTS=1
bundle install
bundle exec rspec --order random
script/check-package
```

The development Gemfile can pin a Git revision. The isolated consumer only uses gem archives and exact versions. The verifier checks the manifest against tracked paths, dependencies, MFA metadata and the package checksum. It requires both entry points, runs the installed examples without Rails, installs RSpec separately, and runs the copied test suite with the installed code and examples. An empty or pending suite fails the check. The outputs in `pkg/` include the archive, SHA-256 file and installed test report.

## Integrating a host

1. Define a versioned Statements vocabulary and review rules. Choose a stable identity domain. Retain old definitions for replay. Separate comparison scope from statement identity and provenance. Use the [API](API.md) and [policies](POLICIES.md) as the contract.
2. Install the graph and [assertions](ASSERTIONS.md) on one connection. Use a unique keyed assertion edge for the projection. The durable source assertion carries its original revision, field references, times and mapping. Keep one canonical claim across equivalent inputs. Check [projection alternatives](PROJECTIONS.md) before changing representation.
3. Install [questions](QUESTIONS.md), [material versions and references](REFERENCES.md), [citations](CITATIONS.md), [decisions](DECISIONS.md) and optionally the [queue](QUEUE.md). The [portable host](../examples/portable_host.rb) demonstrates the order. Use host-owned migrations and retain triggers, functions, keys and indexes in schema dumps. The example's in-memory catalogs and signing secret are for one isolated run.
4. Bind an authorized session to each viewer and project. Keep the graph, ledger, queue and audit on one transaction boundary. Use durable material and actor directories. Scope every count, search, page and graph hop. Rotate the queue access revision with access and policy changes, invalidate stale audiences and verify against live reads. Leave indexing off if that guarantee is unavailable.
5. For existing development tables apply the [observation-time migration](VIEWS.md#upgrade-an-existing-host) before enabling new readers. Leave unknown times null. Refresh the schema cache and prepared statements on existing connections after changing the row shape. A host changing its comparison scope needs an explicit mapping for old question IDs and historical answers. Reconcile ambiguous cases individually.
6. Test a repeatable migration on an isolated copy. Resolve actors and pin exact source and material versions. Report missing or inaccessible inputs. Require renewed review when historical support cannot be verified. Retain original history. Never attach an approval to every newly split scope or fall back to an older answer when the effective decision is hidden.
7. Rebuild and compare question membership, latest and effective decision pointers, citations and projections for all grants. Check IDs, page order, hidden inputs, retries and rollback. Preserve independently owned edges. Roll back to the authoritative host readers if any comparison fails. Keep the original records and audit trail while investigating. Do not replay external deliveries.

## Release checklist

- Verify the dated changelog, compatibility matrix, independent examples, package and checks in a clean consumer. Review visibility, replay, rollback, concurrent imports, conflicts and performance dispositions with the maintainers. Resolve correctness and authorization regressions before release.
- Verify the released Statements version from the registry with no local override. Record the exact dependency versions and artifact hashes. Compare the results with the candidate. Replace the development Git pin once registry verification passes.
- After approval and a green merge, tag the reviewed merge with an annotated version tag. Rebuild from that tag using the same Ruby and RubyGems versions and timestamp. Compare the package digest before the maintainer publishes using MFA. Verify the registry checksum, reinstall both published gems in a fresh consumer and create the matching GitHub release. Never reuse a published tag or overwrite a released version.
