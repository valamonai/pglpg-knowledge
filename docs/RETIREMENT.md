# Correct a decision after its cited support retires

A reviewer accepted five injuries for one team in the first half. The signed register now shows three. The original report revision retired before the correction arrived. Ordinary review shows a pending question with no visible answer. Exactly the same summary can appear when a later reviewer already accepted three and the viewer cannot read that decision.

Keep using [ordinary review](DECISIONS.md) while both sources are current. After retirement, enable this separate operation only for reviewers authorized to inspect the historical record and make a **new decision today**. Imported corrections stay in the host's protected reconciliation workflow. Never reconstruct authority from the last visible history entry.

## Present the evidence

```ruby
review = session.review_after_retirement(question_id)
if review
  previous = review.previous.accepted.fetch(0)
  previous.value
  previous.qualifiers
  previous.citations.map { |c| [c.reference.material.id, c.reference.selector] }
  review.latest.decision.action
  review.current.candidates.each do |candidate|
    # Display the candidate's statement, assertions and source previews.
    candidate.citations.each { |citation| display_source(citation) }
  end
end
```

An unavailable or disabled review returns `nil`. Keep the normal question display and omit privileged controls, explanations and counts. Never show a hidden decision through a fallback. A `RetirementReview` separates three snapshots.

| Field | Meaning |
| --- | --- |
| `previous` | Pinned view of the effective acceptance before retirement. Label its answer historical. |
| `latest` | Pinned view of the latest event. A request or dispute may follow the acceptance. |
| `current` | Live review view with today's eligible candidates and evidence. No answer is preselected. |

Use `review.question` for the current question and `review.citations` for its visible citations. Display the reviewer, time, reason, material version and selector for the prior choice. Let the reviewer inspect current supporting and contradictory sources before making a fresh selection.

## Submit once

```ruby
session.resolve_after_retirement(
  question_id: question_id, token: submitted_token, action: :replace,
  claims: [chosen_claim], citation_ids: [chosen_citation.id],
  reason: "The signed register on page 3 corrects the first-half count."
)
```

Pass the original `review.token` submitted with the form. Ordinary tokens cannot authorize this operation, and retirement tokens cannot authorize ordinary writes. Select exactly one current claim and one or more distinct confirmed `:supports` citations for that claim. Every selected citation needs accessible pinned material and an eligible current supplier. Use `:replace` for a different claim or `:reaffirm` for the same claim with new support. Both require a nonblank reason, even if the property usually permits uncited decisions.

Success returns an ordinary `Resolution` with the current actor, database timestamp, current considered inputs and selected citations. [Knowledge views](VIEWS.md) retain the old decision and its evidence under today's permissions. On `StaleReview`, reload the outcome and require another review if necessary. A concurrent save or a retry after success cannot append the decision twice. Handle `AccessDenied` as unavailable and `InvalidDecision` as a selection or reason error. An unacknowledged audit raises `AdapterError` and rolls back the write.

## Opt in from a host

Install the ordinary PostgreSQL [decision stores](DECISIONS.md#install-the-postgresql-adapter). No schema change to those stores is required. All callbacks below receive `context:` and `project:` in addition to the listed keywords. Require explicit literal `true` for each grant. Implement policy callbacks as repeatable checks without side effects. The writer calls them again under the question lock.

| Adapter callback | Required decision |
| --- | --- |
| `permissions.review_after_retirement?(question_id:)` | Can the current user open a correction involving retired support? Omit this method to disable the feature. |
| `permissions.review?(question_id:)` | Can this user review the ordinary question? |
| `projects.retirement_scope?(question:, latest:, previous:)` | Can the host prove that the historical records still map uniquely to this question? Reject uncertain redirects, split groups or changed population and cutoff semantics. |
| `permissions.resolve?(question:, action:, claims:, citations:, reason:)` | Would this reviewer be allowed to decide on the selected evidence under ordinary policy? |
| `permissions.resolve_after_retirement?(review:, question:, action:, claims:, citations:, reason:)` | Can the user make this specific correction to the historical acceptance? |

The reader checks ordered replay against both stored pointers before trusting historical snapshots. It checks both events, actor visibility, pinned assertion mappings, provenance, graph links, current access to exact material and the single-choice policy. Every supplier of previously selected support must be authoritatively retired. Partial retirement, missing support, revocation, inaccessible history and an ambiguous scope keep the operation unavailable. An agreeing report cannot inherit a previous citation.

Use the [question adapter's revision callback](QUESTIONS.md) to return false only for a verified retired revision. Unknown status must fail closed. Reproject affected assertions when status changes. Use the [review revision](DECISIONS.md#permissions-and-stale-forms) to bind grant, scope, policy, source and material generations to the token. Advance it even for revocation followed by regrant. Serialize external changes with decision writes using the same question lock or a transactionally enforced equivalent. Advance the [queue audience key](QUEUE.md) when visibility changes externally. Keep this operation disabled if the host cannot guarantee these properties.

## Persist the audit

For a correction, `audit.append` receives the ordinary `:resolution_recorded` event with an additional `:retirement` hash. Store it in protected storage linked to the new resolution in the same database transaction. Return literal `true` only after persisting it. The hash includes the preceding `:latest_id` and `:effective_id` as strings and a `:support` array. Each entry records the prior `:citation_id`, `:assertion_id`, `:source_revision` and material `:fingerprint`. The immutable prior resolutions preserve the full inputs and selections. The new resolution records the reason and fresh evidence.

A failure must abort the graph projection, decision, audit and pointer update together. Keep workflow notifications, publication and archival reconciliation in the host. Do not replay previous deliveries or backdate imported events.
