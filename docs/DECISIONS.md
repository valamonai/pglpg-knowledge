# Review decisions

Suppose a curator accepts a gallery assignment based on page 12 of a catalogue. A second card places the artwork in another gallery. The question reopens. The curator can request a signed loan form while everyone with access still sees the accepted gallery.

Run `bundle exec ruby examples/decisions.rb` with `PGLPG_KNOWLEDGE_DATABASE_URL` set to an empty disposable PostgreSQL database. The [example](../examples/decisions.rb) creates this case and rolls it back.

## Review one question

Configure `constraint :citation_required, on: %i[acceptance publishing]` on each [property](POLICIES.md) that needs explicit support. The example uses this rule. Without it, the host can allow decisions without citations.

```ruby
review = session.review(question_id)
# Display review.question.candidates and review.citations to the reviewer.
# Retain this token until submission. The reviewer selects the claim and citation.
decision = session.resolve(
  question_id: question_id, token: review.token, action: :accept,
  claims: [candidate.claim], citation_ids: [support.id]
)

session.resolutions_for(question_id).map(&:action) # => [:accept]
```

Use a typed `QuestionId`. A missing or invisible question returns nil from `review`. A visible review contains the question, its authorized [citations](CITATIONS.md), the latest decision, the effective acceptance and an opaque token. Pass the original token. Generating a new token on submit bypasses the reviewer's opportunity to inspect new information.

Supply the complete selection as arrays of distinct canonical claim refs and typed `CitationId` values. Both arrays default to empty. The writer checks each selected claim against the others under its acceptance policy. When support is required, each chosen claim needs at least one explicitly selected, visible `:supports` citation for that exact claim. A contradiction, suggestion, or supporting passage attributed only to another candidate cannot meet the requirement. Reaffirming or replacing an answer requires a fresh selection. The reviewer may select a still-valid citation again.

To attach an excerpt to a selection, pass `evidence:` in place of `citation_ids:`. Each entry is a `Pglpg::Knowledge::EvidenceSelection.new(citation_id: support.id, excerpt: "North Hall, case 12")`. The excerpt is optional reviewer text. The citation still identifies its original assertion revision, reference selector and material version. Both selection forms preserve the order supplied by the reviewer. `Resolution#evidence` returns the ordered citations and excerpts, and `Resolution#citation_ids` returns their IDs in the same order.

## What each decision changes

Every successful action appends a resolution and advances `latest`. Only the actions below that change the answer update `effective`.

| Action | Required selection | Effect on the accepted answer |
| --- | --- | --- |
| `:accept` | One or more claims when no answer stands | Establish the selected set |
| `:replace` | A different complete set and a reason | Replace the standing set |
| `:reaffirm` | The same complete set | Renew the decision on that set |
| `:request_evidence` | A reason describing what is missing | Keep the current answer |
| `:dispute` | A reason if the host sets `dispute_reason: true` | Keep the current answer |
| `:revoke` | An existing acceptance | Clear it and reopen the question |

The last three actions take no claims and allow zero citations. The host handles any notifications. A newly visible conflict with an accepted answer reopens review. A second report making the same claim adds provenance without reopening the question.

`session.resolutions_for(question_id)` returns visible history in decision order. Each `Resolution` records its typed ID, graph ref, question ID, action, accepted claims for this action, actor ID, reason and time. Its `considered` map pins each visible assertion ID to the claim considered at that time. The `assertion_ids` and the explicitly selected `citation_ids` are separate. New reports cannot change an earlier decision.

Use [knowledge views](VIEWS.md) to read the standing answer at a decision time. `session.resolutions_for` starts from a live question. `session.views(question_id: id).history` can also verify the original inputs of decisions whose reports have since retired.

## When a cited revision retires

A reviewer accepted North Hall using a page from the first register. Another register names South Hall. The order of review and retirement matters.

| Situation | What the reviewer can do |
| --- | --- |
| Both reports and their citations are current | Inspect both and use `:replace` with the South Hall claim, its citation and a reason. Retiring the first report later preserves the correction while its original inputs remain verifiable. |
| A second independent register also names North Hall | Before retirement, use `:reaffirm` with the independent citation to keep North Hall. Agreement alone never changes the evidence selected by a reviewer. |
| The selected citation already lost its supplying revision | A remaining candidate can appear pending with no live answer. Preserve the unresolved change for an authorized operator. A prior decision can still exist. |
| A grant, provenance entry or exact material version is unavailable | Withhold the affected decision. Check access and source integrity through authorized channels. An earlier answer cannot take its place. |

For example, in the [match fixture](../examples/views.rb), start with a fresh fixture and run the following inside its transaction.

```ruby
session = fixture.session
card = fixture.report("first", property: :played_at, value: fixture.venue("North Hall"))
first = fixture.accept(fixture.support(card, "register-1"))
other = fixture.report("second", property: :played_at, value: fixture.venue("South Hall"))
support = fixture.support(other, "register-2")
views = session.views(question_id: first.question_id)

# The example host records retirement before the reviewer decides.
fixture.library.retired << card.source_revision
session.reproject(card.assertion_id)
views.accepted                                   # => []
views.accepted(as_of: first.decided_at).first.resolution == first # => true
fixture.accept(support, action: :replace, reason: "Checked register 2") # raises AccessDenied
```

The historical read checks the exact assertions and selected citations under today's permissions. Live review also needs the selected citation's supplying assertion in the current question. Losing provenance for **any** considered assertion, even a retired alternative, makes that decision unavailable. Update the [queue access key](QUEUE.md) and review revision when host eligibility changes outside the question writer.

A stale submission requires a fresh review. Retrying an already committed request with the same token raises `StaleReview`. If a fresh review still cannot verify the stored decision, the writer refuses even a new `:accept` or `:revoke`. Keep the attempted correction, actor, original time, inputs and citations in a protected reconciliation record. Do not clear pointers, revive a retired report or backdate a replacement. Pointer repair only replays the same decisions.

A host with explicit authority, verified retirement and protected transactional audit storage may opt in to [a separate correction review](RETIREMENT.md). It records a new decision today. The ordinary writer still refuses the example above.

## Install the PostgreSQL adapter

Use the [assertion](ASSERTIONS.md), [question](QUESTIONS.md), [reference](REFERENCES.md) and [citation](CITATIONS.md) stores on the graph connection. Declare the agent label and citation schema before adding the decision projection. In the host migration, provide table names for all dependencies.

```ruby
# In the graph definition
Pglpg::Knowledge::PostgresResolutions.declare_on(self, agent: :Agent)

# In the host migration
Pglpg::Knowledge::PostgresResolutions.create_tables!(
  connection, resolutions: :resolutions, considered: :considered_assertions,
  selections: :selected_citations, questions: Question.table_name,
  assertions: Assertion.table_name, citations: Attribution.table_name,
  nodes_table: Graph.nodes_table
)
```

Map three plain Active Record models to these tables. Keep the trigger functions and deferred foreign keys in schema dumps. The writer inserts the input rows first. Inserting the resolution seals both sets of inputs. PostgreSQL rejects later additions, updates and deletions. Restrict direct writes to the graph, question pointers and underlying tables.

For an existing selections table, call `Pglpg::Knowledge::PostgresResolutions.add_ordered_evidence!(connection, selections: SelectedCitation.table_name)` in the host migration. Earlier rows retain the previous citation-ID ordering and have no excerpts.

```ruby
# Pass this store as resolutions: to Host.new
store = Pglpg::Knowledge::PostgresResolutions.new(
  resolutions: Resolution, considered: ConsideredAssertion, selections: SelectedCitation,
  secret: signing_key, revision: policy.method(:review_revision), dispute_reason: false
) do |**inputs|
  policy.resolution_visibility(**inputs)
end
```

The visibility block receives `context:`, `project:`, `question:`, `actor:`, `claims:`, `citations:` and `action:`. Return graph visibility attributes under `:question`, `:node` and `:links`. The question node is shared across its decisions. Protect each resolution and its edges according to all its inputs. The graph connects a ReviewQuestion to each Resolution through `HAS_RESOLUTION`, and an Agent to the Resolution through `MADE`. A Resolution links to chosen canonical statements through `ACCEPTS` and selected citations through `USES_CITATION`. Each Citation already uses `USES` for its Reference. Reasons and input lists reside in the protected tables.

## Permissions and stale forms

- Supply a private signing key of at least 32 bytes shared by the host processes. Key rotation invalidates open forms. The token binds the actor, graph, domain, project, question version, decision pointers, policy, candidates, visible assertion IDs, citations, material fingerprints and host revision.
- Implement `review_revision(context:, project:, question:)` with a nonblank string or integer. Advance it for changes outside the stored question, including host policy, access and displayed material without citations. Serialize these updates with decision writes under the same question lock. A revision callback alone cannot prevent concurrent changes.
- Provide `actors.current_id` and `actors.fetch_many` returning records with a graph `ref`. Grant `:actors` by string ID and `:resolutions` by `ResolutionId` through `permissions.allowed_ids`. The reader rechecks the actor, original inputs, evidence path and graph projection. A restricted current decision cannot expose a superseded answer. A reviewer missing either required decision cannot submit a replacement.
- Return literal true from `permissions.resolve?(context:, project:, question:, action:, claims:, citations:, reason:)` for authorized reviewers. The writer locks the question, checks the snapshot and rechecks it after the policy callback. The resolution, graph links, pointers, lock version and `:resolution_recorded` audit event commit together.
- Handle `Pglpg::Knowledge::StaleReview` by showing a fresh review for another decision. Handle `InvalidDecision` by asking the reviewer to correct the selection or reason. Treat `AccessDenied` as unavailable.

## Investigate changed evidence

Use [evidence impact](PROVENANCE.md) to find decisions that explicitly selected a citation linked to a withdrawn version. The lookup distinguishes the standing answer, latest decision and earlier history.

## Repair

Reserve `permissions.rebuild_resolutions?(context:, project:, question_id:)` for trusted operators. Calling `session.rebuild_resolutions(question_id)` locks the question and replays its entire ordered history, including decisions hidden from the operator's ordinary review view. It repairs only the latest and effective pointers. A revocation leaves no accepted answer. Repairs increment the lock version and emit `:resolution_pointers_rebuilt` only when a pointer changes.

Use `accepted_facts(limit: 50, offset: 0)` to page over visible facts. Increase the offset by the number returned while `overflow?` is true. Keep all pages in one repeatable-read transaction. The offset counts results after authorization and filtering.
