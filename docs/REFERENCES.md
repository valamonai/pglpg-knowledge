# Versioned material and reusable references

A reference identifies a whole source or a selection within one version. A museum catalogue can have several passages, and reviewers can return to the same passage by ID. A reference alone makes no assertion about a claim. Stance and the reviewer's attribution belong to a separate [citation](CITATIONS.md).

Run `bundle exec ruby examples/references.rb` with `PGLPG_KNOWLEDGE_DATABASE_URL` pointing to an empty disposable PostgreSQL database. The [library example](../examples/references.rb) rolls its fixtures back.

## Locate a passage

```ruby
book = session.materials(["catalogue-v1"]).fetch("catalogue-v1")
selector = Pglpg::Knowledge::Selector.paragraph(2, page: 35)
reference = session.locate(material: book, selector:)

session.reference(reference.id)    # current, visible reference or nil
session.references_for(book.id)     # visible passages on this version
session.locate(material: book, selector:).id == reference.id
```

The returned `Reference` has a typed `ReferenceId`, a graph `ref`, its `material` snapshot and its `selector`. Persist the opaque `reference.id.to_s` and wrap it with `Pglpg::Knowledge::ReferenceId.new(value)` for lookup. The physical node ID can change if a host reconstructs its graph.

## What the host owns

Store files, article captures, URLs, retention rules, previews and retrieval permissions in the application. The gem neither fetches URLs nor opens files. Supply a fresh authorized `MaterialVersion` snapshot through `materials.fetch_many`, keyed by the same opaque string ID as the material node. Use a separate graph node for each version of a source.

```ruby
capture = Pglpg::Knowledge::MaterialVersion.new(
  id: "catalogue-web-v2", ref: version_node, source: document_node,
  kind: :capture, url: "https://museum.example/catalogue",
  blob_id: "capture-2025-02", retrieved_at: Time.utc(2025, 2, 20, 11, 30)
)
```

| Kind | Required metadata | Selections |
| --- | --- | --- |
| `:file` | Immutable `blob_id`, SHA-256 hex digest in `sha256`, or both | Whole item or a passage |
| `:capture` | The file metadata plus `url` and a `Time` in `retrieved_at` | Whole item or a passage |
| `:live_url` | HTTP or HTTPS `url` only | Whole item only, `pinned?` is false |

Never use a URL, filename, secret or access token as a graph ID. A live URL identifies a changing location. To preserve a passage, capture the bytes and allocate a new version ID and node. The host must verify the checksum or guarantee that its blob keys are immutable. Reusing the same metadata for changed bytes would defeat any metadata check. Keep an older version available only under its original ID and current access rules.

## Selectors

Use `Pglpg::Knowledge::Selector`. Page numbers and paragraph numbers start at one. Offsets, time ranges and image coordinates start at zero. Range ends are exclusive. For page-relative coordinates supply `page:`.

| Constructor | Meaning |
| --- | --- |
| `whole` | Complete item |
| `page(35)` | Page 35 |
| `paragraph(2, page: 35)` | Second paragraph on page 35 |
| `quote(exact: "Oil on paper", prefix: "Medium. ", suffix: ".")` | Exact text with optional surrounding context |
| `offsets(start: 10, finish: 32)` | Unicode code points 10 through 31 |
| `region(x: 50, y: 30, width: 80, height: 40)` | Pixel rectangle from the upper left, with positive dimensions |
| `media(start_ms: 1200, end_ms: 4500)` | Interval in integer milliseconds |

Paragraph, quote, offset and region selectors take an optional page. Without a page the selection is relative to the whole version. Exact text preserves case and whitespace. The library validates structure and units. The host verifies that a selection exists in the pinned content and defines the stable text extraction, page and pixel coordinate conventions.

## Graph and migration

Declare the source type before calling the helper. It can be an existing document label. The host creates source and material nodes and the `VERSION_OF` link. For reports, the host can also connect each supplying revision through `PROVIDES`. A reference can be shared across revisions in the same project.

```ruby
# Inside the graph definition
node :Document
node :SourceRevision
Pglpg::Knowledge::PostgresReferences.declare_on(self, source: :Document)
edge :PROVIDES, from: :SourceRevision, to: :MaterialVersion

# In a host migration after installing the graph
Pglpg::Knowledge::PostgresReferences.create_tables!(
  graph.connection, pins: "library_pins", references: "library_passages",
  nodes_table: graph.nodes_table
)
```

The helper declares `MaterialVersion` keyed by `version_id`, `Reference` keyed by `reference_id`, and the directed `VERSION_OF` and `LOCATES` edges. The default source label is `Source`. The graph projection stores opaque keys. Keep selector JSON, including quotes, in protected storage. Apply access controls to the two tables, backups and SQL logs. Preserve both append-only trigger functions when dumping the schema.

Bind the two Active Record models to the graph connection. Supply the optional `references:` argument to `Host.new`. The block sets trusted visibility columns for the new reference node and its link.

```ruby
store = Pglpg::Knowledge::PostgresReferences.new(pins: LibraryPin, references: LibraryPassage) do |context:, project:, material:|
  attrs = policy.reference_attributes(context, project, material)
  { node: attrs, edge: attrs }
end
```

## Authorization and reuse

- The host grants project access, `allowed_ids` for `:materials` (string IDs) and `:references` (typed IDs). The host must authorize the underlying source, its version and the specific passage. Return no material when the viewer cannot read its locator. Apply corresponding graph visibility rules to nodes and edges, including any direct traversals.
- Writes require a trusted graph writer and an explicit `permissions.locate?(context:, project:, material:, selector:)` grant. Validate content bounds and type there. A stale, forged or inaccessible snapshot raises `AccessDenied`. A failed graph or audit operation rolls the write back. Only a new reference emits `reference_created` with its opaque ID. The host supplies the actor.
- A version binding pins its graph endpoints and metadata fingerprint on first use. The unique passage key combines identity domain, project, version ID and selector digest. The store checks the full canonical selector on reuse. An authorized retry returns the same ID. Replacing a file requires a new version. No references follow the replacement.
- Reads recheck grants, the version binding and the graph path from reference through version to source. A missing or hidden reference resolves to nil. Missing or hidden versions return an empty list. Count only the returned references. A change in project access invalidates the session.
- Use one connection for the application transaction, graph, immutable records and audit. Store immutable version metadata or lock it against conflicting changes in the host transaction. Standalone reads use Repeatable Read. Concurrent creation uses Read Committed. Retry serialization failures at the host transaction boundary.
