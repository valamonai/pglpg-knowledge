# Indexed review queue

An operator wants a pending list, a sidebar count and a dashboard that agree about which questions the viewer can see. Use one [question query](QUESTIONS.md) and derive all three reads from it.

```ruby
all = session.questions.for_subject(match).for_property(:injury_count)
work = all.pending
first = work.page(1).per(25)
ids = first.ids
page = first.to_a
pending = work.count
detail = work.find(page.first.id) if page.any?
summary = all.summary
summary.total
summary.pending
summary.reviewed
summary.conflicting
```

`pending` and `reviewed` choose a state. `conflicting` selects questions containing a visible conflicting pair in either state. A reviewed question can still have conflicting candidates. The summary counts questions once. Pagination and ordering affect only `to_a` and `ids`. Use `ids` for a page of typed question IDs without loading complete records. The default order is ascending stable question UUID. Use `order(:desc)` to reverse it. Wrap related reads in one repeatable read transaction to keep the same snapshot across calls.

```ruby
selected = session.questions.search("winter").for_project(:league).conflicting
selected.count
selected.page(2).per(10).to_a
```

Search matches a literal, case-insensitive substring of the UUID, property name and optional host text. A project filter matches an authorized project key on the question. A hit selects the entire question, retaining all visible candidates and evidence. The session's project remains the authorization boundary. Filtering cannot grant cross-project access.

## Install the optional index

Run `bundle exec ruby examples/queue.rb` with `PGLPG_KNOWLEDGE_DATABASE_URL` pointing to a disposable PostgreSQL database. The [scorecard example](../examples/queue.rb) creates two different counts for one question and rolls the transaction back.

Install [PostgresQuestions](QUESTIONS.md) first. Provide a plain Active Record model for the new table on the same graph connection.

```ruby
Pglpg::Knowledge::PostgresQueue.create_table!(
  connection, table: :review_entries, questions: ReviewQuestion.table_name
)

index = Pglpg::Knowledge::PostgresQueue.new(
  entries: ReviewEntry, audience: policy.method(:queue_access_key)
)

questions = Pglpg::Knowledge::PostgresQuestions.new(
  questions: ReviewQuestion, memberships: Membership, contributions: Contribution,
  current: directory.method(:current?), provenance: directory.method(:visible_provenance),
  queue: index, facets: directory.method(:visible_filters)
)
```

The optional `facets` callback receives `context:`, `project:` and the authorized `question:`. Return a hash such as `{ text: "Winter finals", projects: [:league, :cup] }`. Use only visible labels for the supplied candidates. This callback runs before citation counts are loaded. Defaults are no extra text and the bound project. Keep labels stable for the life of the access key. A host without a queue index can use the filters and summary through the live reader.

## Authorization and refresh

The host owns an exact partition of visibility. `queue_access_key(context:, project:)` must return a nonblank string derived from trusted state in the same database snapshot. Include the viewer ID and every relevant grant, policy and label revision. Share a key only among viewers with identical access to records, graph paths, decisions and search terms. The adapter also scopes by graph, identity domain, project and temporal context.

**Advance the access key atomically when an external change affects visibility or filters.** This includes role, clearance, source permission, graph visibility, current revision, comparison policy or host label changes outside the question writer. Reusing a key after a grant changes can disclose a stale aggregate. Leave the queue disabled if the host cannot provide this guarantee. Treat the projection table as protected data. It contains searchable text and per-audience flags. Remove obsolete partitions under the host's retention policy.

Grant `permissions.refresh_queue?(context:, project:)` explicitly to a maintenance session with the target audience's read permissions. Call `session.refresh_queue!` for each active audience. It builds missing or changed entries through the ordinary authorized question reader, including empty markers for invisible questions. It returns true without exposing a hidden row count. Changing an access key starts a new partition. A cold partition uses the live reader until primed. Reads perform no writes.

## How changes reach the queue

Each entry pins a question's internal lock version. The question store increments this version in the same transaction as membership, evidence or decision changes. When moving an assertion, [reproject it](QUESTIONS.md#writes-and-replay) in the host transaction. Both affected questions advance. The original assertion and decision records stay intact.

The reader checks versions against the question index. It excludes outdated rows, calculates only the affected questions from authorized records and merges them into the ordered result before pagination. A changed row that has become invisible contributes nothing. A refresh replaces these entries. On a fully refreshed partition, a count requires no graph reconstruction. The page reader loads complete authorized questions for the selected IDs. A direct lookup always checks current records. No lookup selects a superseded answer when the real replacement is hidden.

The [benchmark](QUEUE_BENCHMARK.md) measures the read path and documents the cost of creating a projection.
