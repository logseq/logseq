# ADR 0028: Page Time Machine with a Temporal Entity Projection

Date: 2026-12-15
Status: Accepted
Supersedes: ADR 0027 for the Time Machine read path

## Context

ADR 0027 implemented read-only page history by reconstructing a whole
DataScript database value through reverse transaction replay. That preserved
canonical whole-DB semantics, but random access cost grows with the distance
from head. A one-year synthetic history required seconds of CPU for a single
cold reconstruction, so it cannot sustain a Time Machine interaction in which
the user drags immediately from the newest version to the oldest one.

The Time Machine requirements are stricter than the original history UI:

- dragging must update the visible page continuously;
- random access must not depend on replaying the whole database journal;
- server and client implementations must remain simple enough to reason about;
- storage and transaction-time overhead must stay proportional to the changed
  entities rather than the whole graph;
- history remains read-only and must never mutate or reset the live graph.

Research into event-sourced outliners such as Thymer suggests the same broad
shape: persist mutation-derived version data at write time, use snapshots or
other compressed representations to avoid log replay, and hydrate history in a
background worker before scrubbing. A direct whole-DB snapshot design is still
too heavy for Logseq because page history normally needs only one outline.

## Decision

Use a **transaction-time temporal entity projection** as the Time Machine data
model. Do not reconstruct or replay a historical DataScript database for page
history reads.

### 1. Capture changed entity states when each transaction commits

For every transaction, record one row for each changed entity that has a stable
`block/uuid`:

```text
(version, eid, uuid, page/parent identity, title, order, outline exclusion,
 payload, baseline page/parent identity, baseline title/order/exclusion/payload)
```

The payload is the entity's wildcard pull representation at that transaction
boundary, with one deliberate annotation: bare reference stubs produced by the
wildcard pull (`{:db/id n}`) also carry the referenced entity's stable
`block/uuid` and/or `db/ident` when available. Property-valued entities also
carry a small `logseq.temporal/property-refs` annotation mapping property
idents to property-definition UUIDs; unlike reference values, property names
are map keys and otherwise cannot be resolved after the property entity is
renamed or deleted. Integer entity ids are local
physical identifiers, so those stable identities are required to resolve
references consistently after remote hydration. Title, order, and
outline-exclusion flags are also duplicated into narrow columns because they
are the only content fields needed by scrubbing previews. The exclusion flags
mirror production outline filtering for generated property values. Page and parent
identity are stored both as local entity ids for diagnostics and as UUIDs for
cross-replica identity. UUIDs are authoritative because server integer entity
ids are not stable client-local identities.

Every change to a pre-existing entity also stores its pre-change baseline. The
first recorded change therefore acts as a lazy baseline and avoids an upfront
whole-graph backfill when the feature is enabled for an existing graph. Keeping
the baseline on every row also makes time-based retention pruning safe without
a compaction pass: after older rows expire, the first remaining later row still
describes the entity state immediately before that row.

The server writes this projection beside the sync journal in its per-graph
SQLite storage. Local-only graphs write the same projection in the client-ops
SQLite store. Historical data is never written into the canonical graph as
blocks or entities.

### 2. Resolve page versions with indexed as-of queries

A page version read performs these steps:

1. collect the page entity UUID, UUIDs currently in the page, and UUIDs whose
   projection rows were ever associated with the page, including descendants
   reachable through historical parent links;
2. choose each UUID's latest row at or before the target version;
3. if no such row exists, inspect the first later row:
   - its baseline represents the unchanged pre-projection state;
   - absence of a baseline means the entity did not exist yet;
4. use the current immutable DB value only for entities with no projection
   rows, because those entities have not changed since projection activation;
5. assemble the parent/child outline directly from the resolved rows, using
   parent-chain reachability rather than the denormalized `block/page` attribute
   (matching production `_parent` traversal);
6. resolve reference values through the same temporal boundary. Tags,
   `block/refs`, page references embedded as `[[uuid]]` in titles,
   `logseq.property/created-by-ref`, and reference-valued user/logseq/plugin properties
   are expanded to summaries using the referenced entity's state as of the
   requested version. Node property value wrappers created by that property are
   resolved through to their target when the wrapper title is the target UUID,
   matching production node-property semantics. A referenced entity that is renamed or deleted later
   therefore does not rewrite or blank the earlier version; at versions after
   deletion it is absent, while versions before deletion use the deletion row's
   baseline. References with no projection rows can safely use live state for
   the same unchanged-since-activation reason as outline entities.
7. resolve the page entity through the same boundary and derive
   production-shaped read-only property rows from temporal payloads. The page
   title, page properties, own block properties, and class-inherited property
   declarations use the temporal property definition (through the
   property-reference annotation or class property ref UUID), mirror production
   ordering and positioned-property placement, and resolve reference values
   temporally. The UI renders these rows through the normal property key/value
   components with mutation controls disabled; it does not query the live
   property worker.

This is an indexed SQL as-of query plus tree assembly. It is not log replay,
does not construct a historical DataScript DB value, and does not touch the
live connection.

Inline reference rendering uses the same boundary. Tags remain in UUID form
instead of being rewritten to live name references. The UI primes a temporary,
owner-scoped reference metadata cache from the rich temporal tree: only blocks
belonging to the mounted Time Machine tree may resolve through it, and it is
cleared when Time Machine closes or changes versions. Preview rows seed
placeholder entries for UUID and plain-name references so hot scrubbing does
not fall through to live `thread-api/pull` lookups; exact temporal metadata
replaces those placeholders when the rich tree arrives.

Historical block selection is also temporal rather than live-outliner backed.
Pointer, Shift, and modifier selection use the flattened temporal row order.
Copy serializes the selected temporal tree to Markdown/HTML and, once the rich
tree is available, writes the structured Logseq clipboard payload from temporal
wire data. Cut and other mutations are disabled. This copy path never calls the
live block export endpoints, which is necessary for blocks deleted from the
current graph. Because browser copy accelerators require a real document
selection, the panel mirrors the selected Markdown into an invisible selectable
node; focus remains on the visible Copy button because browsers do not treat an
invisible focused element as a valid copy target. The copy event still replaces
that plain mirror payload with the complete temporal clipboard representation.

Exact reconstruction is defined from projection activation forward. Versions
before activation are hidden from the timeline. This boundary is deliberate:
without either a baseline or an initial backfill, pre-activation deletion and
movement cannot always be reconstructed exactly.

### 3. Hydrate remote projections once, then read locally

The server exposes a page-projection endpoint returning projection rows after
a watermark. The worker caches those rows in client-ops SQLite and records a
per-page watermark. Opening Time Machine starts hydration in the background.
Subsequent scrubbing uses local indexed reads rather than one network request
per version.

Projection rows are immutable and keyed by transaction version/entity identity,
so rows for multiple pages can coexist. Incremental hydration appends rows
after the stored watermark instead of downloading the page projection again.
The response also carries the server retention watermark so the client can
drop expired hydrated rows without needing a local copy of every journal row.

For E2EE graphs the server only sees encrypted `block/title` and `block/name`
values. Hydration decrypts those two fields in the worker with the graph key
before storing rows in client-ops SQLite. Structural identity, ordering, page,
and parent data remain unencrypted synchronization metadata, as they are in
the forward sync journal.

Large titles use the same object indirection as live sync. When a hydrated row
contains the empty title placeholder plus `logseq.property.sync/large-title-object`,
hydration downloads and decrypts that object, verifies the plaintext checksum
when present, and stores the real title in both the lightweight title column
and wildcard payload before the row is cached. Duplicate object downloads are
shared within one hydration batch.

Page hydration also scans direct reference identities in the page rows and
uses a bounded entity-projection endpoint to fetch rows for referenced
entities after their individual watermarks. The recursive closure is limited
to references that affect interpretation of those direct references:
node-property wrapper targets, property definitions, class inheritance, and
property descriptions. It deliberately does not hydrate arbitrary nested links
of referenced pages, which would make one page history read fan out across a
highly connected graph. Structural `block/page` and `block/parent` references
are also excluded from this reference closure; they describe outline ownership
rather than display targets.

### 4. Keep the UI interaction cheap

The Time Machine control is inline at the bottom of the current page rather
than a separate dialog. It snaps to recorded versions. Pointer input updates UI
state synchronously. Preview requests are serialized latest-request-wins,
throttled to a short trailing interval, and coalesced by snapped version, so a
fast drag cannot create unbounded worker traffic while the page still refreshes
continuously. Completed preview rows are cached per version.

Dragging uses a lightweight preview endpoint. The worker resolves the same
temporal page projection but returns only flat `(uuid,title,level,db/id)` rows
plus the page title; the UI renders those rows immediately. Preview assembly
uses the narrow title, order, and parent columns and leaves wildcard payload
transit strings undecoded.
Only the final rich-tree read decodes wildcard payloads. Releasing or pausing
the pointer fetches that full tree once. This matches the interaction contract:
content itself keeps updating during the drag, while expensive payload decoding
and exact temporal property resolution are deferred until the target settles.
Preview responses do not carry property rows; to avoid visual flicker the UI
transiently retains the previous version's mounted property areas while
scrubbing and replaces them with exact temporal data when the rich response
arrives.

The detail outline is a flattened virtualized list. Only the visible window
plus overscan is mounted, which is necessary for long pages: mounting and
reconciling every row was the dominant main-thread cost even after worker
latency became small. The UI canonicalizes unchanged row objects across
versions so virtual-row reconciliation can retain DOM rows and update only rows
whose content, depth, or membership changed. High-frequency slider, header,
and status updates use stable mounted elements with reactive leaf properties
rather than dynamic subtree remounts.

Timeline metadata is fetched in bounded chunks because it is small compared
with page content; the inline control does not mount a per-version sidebar DOM.

### 5. Remove reverse replay from the Time Machine path

Reverse transaction replay is no longer used by page history. The history
journal retains transaction metadata needed for timelines, attribution, and
retention, but Time Machine correctness does not depend on reverse payloads or
whole-DB replay. Undo/redo continues to use its existing client-op inverse
data independently.

## Performance consequences

Browser validation on a recreated 230-block long-page fixture, using
production bundles and screen recording, reached 59.7 fps during rapid inline
scrubbing versus a 59.7 fps idle baseline in the same instrumented environment.
Preview endpoint round trips had a median of 3.94 ms and a cold maximum of
27.40 ms, with zero of 41 measured calls above 100 ms. Before detail-row
virtualization, the earlier dialog implementation reached only approximately
28-35 fps even when preview round trips were already fast, confirming that row
mounting rather than the temporal read path was the remaining bottleneck.

The temporal SQL shape matters at graph scale. Candidate collection uses
separate equality-seeded recursive branches with frontier-first `cross join`
so SQLite performs indexed seeks instead of scanning the projection table.
Boundary selection likewise groups candidate UUIDs once and then uses
`cross join` into the `(source,uuid,version)` index. A naive correlated
as-of query or ORed recursive CTE degenerates into repeated large index scans
as history grows.

Cost is proportional to the number of entities in the page and the number of
entities changed by a transaction, not to the distance from head or the size
of the whole graph. Bulk imports and large batch edits intentionally write
more projection rows because they change more entities. Cold preview reads
still pay indexed SQL and row-assembly costs; wildcard payload decoding is
limited to rich reads and migration rows. The first remote read pays projection
hydration.

## Consequences

Positive:

- random access latency is independent of distance from head;
- no historical DB reset or live-graph mutation is possible;
- reads are local after remote projection hydration;
- server and client share one simple row format;
- storage growth is proportional to changed entities and bounded by retention
  without a separate compaction pipeline;
- UUID-keyed assembly avoids cross-replica integer-eid identity bugs.

Negative and accepted:

- wildcard entity payloads duplicate more data than a minimal operation log;
- exact history starts at projection activation rather than graph creation for
  existing graphs;
- rendering fidelity depends on wildcard pull payloads and may not reproduce
  every production expansion exactly for exotic nested reference titles or
  class-inheritance metadata;
- temporal property derivation is intentionally read-only. Closed-value picker
  choice lists and other edit-time metadata are not reconstructed exactly,
  although historical closed values themselves are resolved as reference
  targets. Some class-inheritance and production policy edge cases remain
  approximations of the live property pipeline;
- large batch transactions pay additional write-time projection cost;
- the first remote hydration can be large for a very long-lived page;
- nested pages whose descendants have no projection rows remain a membership
  boundary. Those unchanged descendants are supplied from the current DB, so an
  embedding change can make a nested-page subtree reflect current rather than
  exact historical content. Connector rows or an additional projection index
  could close this gap, but are intentionally deferred because they add write
  and storage complexity for a legacy nesting edge case.

## Alternatives considered

### Whole-DB reverse replay

Preserves canonical whole-DB semantics but cold random access is proportional
to journal distance. Rejected for Time Machine because it cannot meet the
interaction requirement without persistent checkpoints and multi-root GC.

### Persistent whole-DB checkpoints

Bounds replay distance and retains exact whole-DB semantics, but requires
multi-root-aware storage GC and operational migration of index roots. Rejected
as excessive complexity for a page-scoped UX.

### Page snapshots

Simple reads but duplicate unchanged content per version and handle moves,
deletions, and shared references poorly. Rejected because storage amplification
and membership semantics are worse than entity-granular versions.

### Mutation-log replay scoped to a page

Lower storage than state rows, but correctness depends on replaying operations
in order and reconstructing complex membership effects. Rejected because it
reintroduces replay logic and makes random-access latency depend on operation
count.

## Validation requirements

- server tests covering baseline capture, moves out of and back into a page,
  projection rows, attribution, and activation filtering;
- native worker integration covering baseline, edit, move-out, move-back,
  head, read-only behavior, live-database immutability, remote projection
  hydration/watermark deduplication, and temporal isolation of renamed/deleted
  page references, tags, and single/cardinality-many property values whose
  entities no longer exist in the live database;
- browser validation on a long page measuring continuous scrubbing,
  post-hydration endpoint latency, correct preview/rich rendering transitions,
  temporal page title/property rendering, retained DOM rows for unchanged
  blocks, and read-only temporal block selection/copy through pointer, keyboard,
  and clipboard-button paths;
- production UI compilation and i18n validation for all new user-facing text.
