# Source provenance and evidence impact

Five reports cite five articles that quote the same interview. A reviewer can trace those articles to one primary source. Independence remains unknown until someone assesses it. When the interview is withdrawn, the reviewer can find which decisions used those articles.

Run `bundle exec ruby examples/provenance.rb` with `PGLPG_KNOWLEDGE_DATABASE_URL` set to an empty disposable PostgreSQL database. The [museum example](../examples/provenance.rb) creates this case and rolls it back.

## Trace a claim to its origins

```ruby
result = session.provenance_for(question_id: question.id, claim: candidate.claim)
result.counts.reports              # => 5
result.counts.publications         # => 5
result.counts.primary_sources      # => 1
result.counts.independent_sources  # => nil
result.citations.map(&:stance)
result.trace.versions.keys
result.trace.dependencies.map { |link| [link.version_id, link.relation, link.upstream_id] }
```

Pass a typed question ID and the canonical claim ref. An unavailable candidate returns nil. A visible claim without citations still has its report count and an empty source trace. Only confirmed [citations](CITATIONS.md) start a trace. Supporting and contradicting citations retain their stance. A file attached to a report or a suggested attribution contributes no evidence by itself.

| Count | Meaning within the viewer's permissions |
| --- | --- |
| `reports` | Distinct report IDs behind the candidate's current assertions, using the [question adapter](QUESTIONS.md) |
| `publications` | Distinct source nodes explicitly classified as publications among the cited and upstream versions |
| `primary_sources` | Distinct source nodes explicitly classified as primary sources |
| `independent_sources` | Distinct host-assessed independence groups, or nil when the result is unknown |

A publication can be a primary source. Several versions of the same document count once per category. The library never infers independence from different URLs, different publishers or an absence of visible dependencies. To return an independence count, every primary version must have an explicit group, all versions of each primary source must agree and every visible branch must reach an assessed origin. An unresolved cycle or unclassified leaf leaves the count unknown.

## Inspect a version or a withdrawal

```ruby
versions = session.versions_for(document_ref)
origins = session.origins_for(version_id)
impact = session.evidence_impact(version_id)
impact.trace.profiles.fetch(version_id).withdrawn?
impact.claims
impact.citations
impact.decisions.select(&:effective?).map(&:resolution)
impact.decisions.select(&:historical?).map(&:citation_ids)
```

`versions_for` takes a source node ref and returns visible [material versions](REFERENCES.md) ordered by version ID. An absent or inaccessible source yields an empty list. Pass an opaque version ID string to `origins_for` or `evidence_impact`. Both return nil for a missing or hidden version. The former follows upstream dependencies. The latter starts at the specified version and follows reverse links to dependent versions. A sibling version of the same document needs its own explicit link to appear in the trace.

The impact result lists distinct canonical claim refs and all visible citations to the affected versions. Each decision entry records the [resolution](DECISIONS.md) and only the selected citation IDs that intersect the trace. An unselected citation can identify a dependent claim without implicating a decision. An acceptance can remain `effective?` while a request for more evidence is `latest?`. Earlier decisions that are neither latest nor effective are `historical?`. A hidden current pointer suppresses decision results for that question. It cannot restore an older acceptance.

Keep a withdrawn snapshot in the authorized version directory and mark its profile `:withdrawn`. Withdrawal is a signal to investigate. The lookup leaves claims, citations, decisions and acceptance unchanged. Revoking access or replacing a pinned file instead makes the earlier path unavailable. Recheck permissions on every read and advance the host review revision for material changes that affect open reviews.

## Configure the host

Add the following edges after declaring MaterialVersion. The host owns dependency assertions and their permissions. Use the regular graph writer with your visibility attributes. Each edge points from the dependent version to its source version.

```ruby
# In the graph definition
Pglpg::Knowledge::SourceProvenance.declare_on(self)

# During authorized import
edge = context.insert_edge(:QUOTES, from: article.ref, to: interview.ref, attrs: visibility)
```

| Edge | Trace relation | Meaning |
| --- | --- | --- |
| `QUOTES` | `:quotes` | Reproduces part of another version |
| `DERIVED_FROM` | `:derived_from` | Uses another version to create this one |
| `REVISION_OF` | `:revision_of` | Revises an earlier version |
| `HAD_PRIMARY_SOURCE` | `:had_primary_source` | Identifies a primary source for this version |

The read adapter uses the existing PostgreSQL stores through [PostgresResolutions](DECISIONS.md). Configure the optional `provenance:` keyword on `Host.new`. The question store's existing `provenance:` callback still supplies report IDs.

```ruby
adapter = Pglpg::Knowledge::SourceProvenance.new(
  dimensions: %i[authenticity relevance completeness reliability]
) do |context:, project:, materials:|
  directory.visible_profiles(context:, project:, materials:)
end

# An example entry in the directory's hash, keyed by version ID
profile = Pglpg::Knowledge::SourceProfile.new(
  primary: true, publication: false, status: :current,
  independence_group: "interview-group-a",
  assessments: { authenticity: :checked, reliability: :unknown }
)
```

Return only viewer-authorized profiles and opaque group IDs. A missing profile defaults to unknown status with no classifications or assessments. Status can be `:current`, `:withdrawn` or `:unknown`. The host defines the meaning of each enabled dimension and its symbolic findings. No dimensions are enabled by default. Assessments never combine into a truth score or change an acceptance policy.

## Permissions and limits

- Grant dependency edge refs through `permissions.allowed_ids(context:, project:, kind: :dependencies, ids:)`. The graph checks nodes and edges at each hop. The directory rechecks material grants, version bindings and the visible VERSION_OF path before expansion. Hidden intermediates cannot connect visible endpoints or cause an overflow signal.
- Each lookup uses one graph connection and a repeatable read snapshot when opening its own transaction. Use the same snapshot for the profile directory and permission callbacks. An existing host transaction controls isolation.
- Traversal visits a version once at its shortest visible distance. Duplicate links collapse by dependent version, relation and upstream version. The trace records these links in their original direction for both queries.
- `max_depth:` defaults to 4 and accepts 0 through 8. `max_versions:` defaults to 100 and accepts 1 through 250, including starting versions. Version listing accepts just the version limit. The dependency limit is 1,000 distinct visible links. An additional visible version or link beyond a limit raises `Pglpg::Knowledge::TraversalLimit`. No partial counts are returned.
- Impact reads share verified question, assertion and citation inputs within the lookup. Graph verification still incurs work per distinct claim and decision. These calls serve individual investigations and do not implement a paginated review queue.
