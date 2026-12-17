# Review policies

A property can have many proposed statements. Its review policy determines which statements can pass each stage and how many answers can stand together within one comparison scope.

## Configure a policy

```ruby
vocabulary = Pglpg::Statements.define do
  property :item_count do
    subject :Collection
    datatype :quantity
    unit :item
    qualifier :year, :string, scope: :required
    qualifier :catalog, :string, scope: false
  end
end

review = Pglpg::Knowledge.define(vocabulary:) do
  single :item_count do
    constraint :integer
    constraint :minimum, 0
    constraint :maximum, 500, on: :ingestion, severity: :warning
    constraint :allowed_qualifiers, :year, :catalog
    constraint :required_qualifier, :catalog, on: :publishing
    constraint :citation_required, on: %i[acceptance publishing]
  end
end

collection = Pglpg::Ref.new(:museum, :node, 1)
input = { subject: collection, property: :item_count, value: 12 }
check = review.validate(input, stage: :ingestion)
check.valid?                    # true
check.warnings.first.rule       # :incomplete_scope
check.warnings.first.path       # [:qualifiers]
check.warnings.first.message_key # "pglpg.knowledge.incomplete_scope"
```

Set `stage:` to `:ingestion`, `:acceptance` or `:publishing`. A constraint defaults to all three stages and severity `:error`. Specify a stage or array in `on:`. A warning appears in the result and allows the operation. Any error makes `valid?` false. Validation evaluates a proposed operation without writing or granting approval.

Pass a statement or an attribute hash accepted by `vocabulary.build`. The result exposes the normalized `statement`, `violations`, `errors` and `warnings`. A malformed proposition can have a nil statement. Each violation has a `path`, `rule`, `stage`, `severity` and a stable `message_key` for host localization.

## Data quality

The vocabulary defines types, supported qualifiers, versions and units. Hard type errors and invalid references are reported with Statements error codes. A bare node reference carries no label. Storage must verify the labels and visibility of subject, object and qualifier nodes before writing. Use the session API to check graph membership. Place unconditional data invariants in the vocabulary and stage-specific review thresholds in the policy.

| Constraint | Behavior |
| --- | --- |
| `:integer` | Check the amount and every supplied bound in the declared unit. |
| `:minimum, low`, `:maximum, high` | Inclusive checks after exact unit conversion. Use integer or finite BigDecimal thresholds. Missing bounds stay open. |
| `:allowed_qualifiers, *names` | Restrict the declared qualifiers allowed at this stage. With no names, forbid all qualifiers. |
| `:required_qualifier, name` | Require at least one concrete occurrence of a declared qualifier. |
| `:citation_required` | Require a selected, authorized supporting link to the exact statement. |

An unknown value or incomplete required scope gives a warning during ingestion and an error during acceptance and publishing. Explicit absence (`Values.no_value`) is distinct from unknown. Numeric checks apply to concrete quantities. Missing required scope yields a nil key and cannot form a general-purpose group.

## Comparisons and selections

Define separators once through the versioned vocabulary's qualifier `scope:` option. Here the year separates questions. The catalog remains part of statement identity. Changing a separator requires a new property version and an explicit migration of stored memberships.

`review.compare(left, right)` compares two statements in one identity domain. It returns `:equivalent`, `:compatible`, `:conflicting`, `:different_scope` or `:indeterminate`. Disjoint values conflict under `single` and coexist under `multiple` by default. Set `conflicts: :disjoint` or `conflicts: :coexist` on the declaration to override that choice. Explicit absence conflicts with a concrete alternative in the same scope. Overlapping intervals can be compatible.

Pass `accepted:` as the **other effective statements that would remain after the operation**, within the same domain. For a replacement exclude the retiring answer. Ingestion ignores this list. On acceptance and publishing a single-choice policy permits only one distinct statement identity in a scope, including when two alternatives overlap. Equivalent retries do not consume another slot. Under multiple choice, conflicting selections yield a conflict error. Candidate storage and the number of proposed answers remain unrestricted.

## Citation checks

```ruby
check = session.validate(input.merge(qualifiers: { year: "2024" }),
                         stage: :acceptance, accepted: [], citation_ids: [17, 21])
```

The example uses integer IDs from a custom reader. Configure `citations:` on the [host](HOST.md) or use [PostgresCitations](CITATIONS.md) with typed citation IDs. The registry's host-independent check cannot satisfy a citation requirement. A session also fails closed when its citation adapter is missing. An empty selection, invisible link, contradiction or support for a different candidate cannot satisfy the rule.

Build `accepted:` from authoritative records under the question lock. Recheck each selected citation's visibility, material version and attribution inside the same host transaction. Require a valid result before writing. Never trust a client-provided list of standing answers, raw support flags or counts. A standalone validation result is a preview. The [decision writer](DECISIONS.md) locks the question and validates the complete proposed answer before saving.
