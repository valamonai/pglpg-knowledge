# Claim-specific citations

A reviewer can use the same catalogue entry to support one proposed gallery and contradict another. Both decisions about the passage are explicit. A report supplying the catalogue contributes provenance. Neither the attachment nor its [passage reference](REFERENCES.md) establishes support by itself.

The [museum example](../examples/citations.rb) records two proposals, locates a passage and attributes it to both candidates. Set `PGLPG_KNOWLEDGE_DATABASE_URL` to an empty disposable PostgreSQL database and run `bundle exec ruby examples/citations.rb`. The example rolls its fixtures back.

## Attribute a passage

```ruby
question = session.questions.find(question_id)
first, second = question.candidates
input = {
  question_id: question.id,
  supplied_by: first.assertion_ids.fetch(0),
  reference_id: passage.id
}

support = session.cite(**input, claim: first.claim, stance: :supports)
opposite = session.cite(**input, claim: second.claim, stance: :contradicts)
session.citation(support.id)
session.citations_for(question_id: question.id, claim: second.claim)
```

Choose the actual supplying assertion and target by ID in a real review. Candidate order carries no preference. The typed `AssertionId` in `supplied_by` identifies the immutable revision that provided the material. It may belong to another candidate in the same visible [question](QUESTIONS.md). The revision must have a visible `PROVIDES` edge to the precise material version, which must be pinned. Capture a live article before citing it.

The returned `Citation` contains a typed `CitationId`, its graph `ref`, `question_id`, canonical `claim` ref, authorized `reference`, `supplied_by`, `source_revision`, `stance`, `actor_id` and `created_at`. The authenticated host supplies the actor. PostgreSQL timestamps the record. Store the opaque ID and reconstruct it with `Pglpg::Knowledge::CitationId.new(value)`.

Two passages from the same material yield two references and can both support one claim. Several reviewers may attribute the same passage. Retrying the same action returns its original ID. An incompatible retry by the same actor for that question, claim, supplying assertion and reference fails. Attribution rows are immutable. Corrections and withdrawal policy require separate history.

## Check selected evidence

```ruby
session.validate(first.statement, stage: :acceptance, citation_ids: [support.id])
session.validate(second.statement, stage: :acceptance, citation_ids: [opposite.id])
```

Configure `constraint :citation_required, on: %i[acceptance publishing]` on the property to require support. The first selection above supplies support. The second supplies only contradiction. Validation compares the complete authorized statement identity, including scope, qualifiers and value. It ignores unrelated selections, suggestions and invisible records. This check previews eligibility. A decision writer still needs to recheck every selected ID and the complete review snapshot inside its transaction.

With this adapter, `counts.evidence` counts distinct visible reference IDs across confirmed supporting and contradicting citations. A shared passage counts once at question level and once on each affected candidate. The host continues to supply independent source and report identities. Evidence counts convey neither stance nor acceptance.

## Install the PostgreSQL adapter

Install the [assertion](ASSERTIONS.md), [question](QUESTIONS.md) and [reference](REFERENCES.md) stores on one graph connection. Declare the graph types after the canonical statement and reference types. The host supplies the revision and its `PROVIDES` relationship.

```ruby
# Inside the graph definition
edge :PROVIDES, from: :SourceRevision, to: :MaterialVersion
Pglpg::Knowledge::PostgresCitations.declare_on(self)

# Inside the host migration
Pglpg::Knowledge::PostgresCitations.create_table!(
  graph.connection, table: "library_attributions", questions: "library_questions",
  assertions: "library_assertions", references: "library_passages", nodes_table: graph.nodes_table
)

# Supply this store as the citations: adapter on Host.new
store = Pglpg::Knowledge::PostgresCitations.new(model: Attribution) do |**inputs|
  attrs = policy.citation_visibility(**inputs)
  { node: attrs, links: attrs }
end
```

The authoritative table stores the claim, question, assertion, reference, stance, actor, timestamp and optional suggestion origin. It enforces foreign keys, retry uniqueness and an append-only trigger. Keep the trigger function in schema dumps. The graph stores an opaque Citation key with one `USES` edge to the Reference and either `SUPPORTS` or `CONTRADICTS` to the canonical claim.

## Host policy and visibility

- The visibility block and `permissions.cite?` receive `context:`, `project:`, `candidate:`, `assertion:`, `reference:` and `stance:`. Require a human reviewer grant. Restrict the node and links at least as tightly as the claim, supplying revision and material. The host must also enforce passage-level and actor visibility.
- Grant `allowed_ids` separately for `:citations` and `:citation_suggestions`, using the corresponding typed IDs. The library also checks the original assertion, current question membership, supplying relationship, reference, version fingerprint, graph paths and project permissions. Reads omit invisible or stale results. A missing or restricted citation returns nil. Denied writes raise `AccessDenied`.
- New citations lock the question and increment its internal lock version. The record, projection, lock change and `citation_created` audit event share a transaction. Rejected operations roll back together. Serialize changes to host permissions, material bindings and supplying relationships with the same transaction when they can race with attribution. Protect immutable graph projections against direct writes.
- Existing custom citation readers can continue to implement [the host interface](HOST.md). The PostgreSQL writer requires all three companion stores.

## Optional suggestions

Suggestion processing is disabled by default. To enable it, explicitly configure `suggestions: true` and a separate `permissions.suggest_citation?` grant for the processor. The host supplies the suggestion. The gem makes no model or retrieval calls.

```ruby
draft = processor_session.suggest_citation(**input, claim: first.claim, stance: :supports)
reviewer_session.citation_suggestion(draft.id)
reviewer_session.citation_suggestions_for(question_id: question.id, claim: first.claim)
confirmed = reviewer_session.confirm_citation(draft.id)
```

A suggestion has a separate `SuggestionId`, actor, timestamp and audit event. It creates no graph support, contributes no evidence count and cannot satisfy validation. A different authorized reviewer must explicitly confirm it. Confirmation reloads the draft and current evidence path, writes a new citation with the reviewer's identity and links the two records. Suggestion lookups retain the original history, including confirmed proposals.
