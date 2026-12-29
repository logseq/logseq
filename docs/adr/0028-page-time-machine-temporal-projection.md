# ADR 0028: Page Time Machine with a Compact Temporal Entity Projection

Date: 2026-12-29
Status: Accepted

## Context

Read-only page history via whole-database reverse transaction replay preserves
canonical whole-DB semantics, but random-access latency scales with distance
from head and cannot sustain a Time Machine interaction in which the user drags
continuously from the newest version to the oldest one.

## Decision

Maintain a sampled projection of changed entities alongside the sync journal.
Reads resolve the requested checkpoint directly. They never restore an old
database into the live connection.

### Ordinary sync and master clients

The graph, journal, transaction number and checksum remain authoritative.
A master client can send and receive every edit without calling a history
endpoint. Keep the master journal schema, graph schema, handshake, receipts,
snapshot format and incremental sync messages unchanged. No graph rewrite or
capability negotiation is needed.

An existing graph starts recording history when the projection becomes
available. Earlier journal entries do not imply historical coverage. Keep
history initialization and writes separate from ordinary sync. The server
commits a gap marker with the journal entry, then runs a separate SQLite
transaction to publish the projection and clear the marker. A crash between
commits or a projection rollback leaves the marker intact. History reads
return HTTP 503 until the graph receives a fresh snapshot. Ordinary sync
continues. Installing a replacement snapshot clears local history coverage,
including on receipt-based repairs.

The server writes `history-head` alongside `t` in graph-local metadata.
An older server can advance `t` without updating this marker, or clear both
markers during snapshot replacement while leaving history tables in place.
When reopening a populated projection, a missing or mismatched marker signals
a gap. The server checks for gaps after asynchronous sync admission and
immediately before reading history.

### 1. Compact 10-column schema with uniform `version = 0` baselines

The sync server stores the following ten columns in `history_entity_version`.
The worker adds a `source` discriminator to the primary key and keeps decoded
text in client-ops SQLite.

```sql
history_entity_version (
  version          INTEGER NOT NULL,
  eid              INTEGER NOT NULL,
  uuid             TEXT    NOT NULL,
  deleted          INTEGER NOT NULL DEFAULT 0,
  page_uuid        TEXT,
  parent_uuid      TEXT,
  title            BLOB,
  block_order      TEXT,
  outline_excluded INTEGER NOT NULL DEFAULT 0,
  payload          BLOB,
  PRIMARY KEY (version, uuid)
)
```

With one auxiliary index `(uuid, version DESC)` and two deduplicated
`WITHOUT ROWID` edge tables replacing wide composite indexes:

```sql
history_page_entity  (page_uuid TEXT, uuid TEXT, first_version INTEGER, PRIMARY KEY (page_uuid, uuid)) WITHOUT ROWID
history_parent_child (parent_uuid TEXT, child_uuid TEXT, first_version INTEGER, PRIMARY KEY (parent_uuid, child_uuid)) WITHOUT ROWID
```

Key storage optimizations:

- **No `baseline_*` columns**: if an entity already existed before its first
  recorded change, that first change lazily writes its pre-change state as an
  ordinary `version = 0` row. Newly created entities do not write a `version = 0`
  row. Repeated edits to an entity never duplicate baseline state.
- **Single-`DELETE` retention pruning**: pruning versions `<= cutoff` deletes
  expired rows in a single statement, retaining only the latest `<= cutoff` row
  for entities that still have surviving changes at `version > cutoff`. Entities
  with no later changes drop all expired rows cleanly because unchanged entities
  fall through to live DB state. `tx_page` and orphan edge rows are cleaned in
  the same pass while `tx_log` remains untouched for forward sync.
- **Five-minute checkpoints.** The first contributing transaction in each
  graph-wide window sets the checkpoint ID. Later transactions in that window
  replace only the affected entity states and update attribution on the pages
  they touch. If Alice edits A at transaction 10 and Bob edits B at 11, both
  pages show checkpoint 10. A still shows Alice and B shows Bob. An edit to A
  at 12 updates A's content and author without renumbering B or any old edges.
- **Stripped payloads**: `compact-temporal-payload` strips attributes already
  stored in structured columns (`:db/id`, `:block/uuid`, `:block/title`,
  `:block/order`, `:block/page`, `:block/parent`) as well as `:block/updated-at`.
  Pure text blocks store `payload = NULL`. Rich reads reconstruct the full
  wildcard pull map from columns + stripped payload.
- **Transparent raw-deflate BLOB compression**: `title` and `payload` values
  exceeding the compression threshold are stored as raw-deflate SQLite `BLOB`s
  only when compressed bytes are smaller than plain text; reads transparently
  decompress `BLOB`s and pass `TEXT` through unchanged.
- **Page attribution.** `tx_page` records only page
  ownership derived from the modified entity and its `:block/page` /
  `:block/parent` links. References (`:block/refs`, `:block/tags`) do not
  contaminate referenced pages' timelines with unrelated versions.

### 2. Resolve page versions with indexed as-of queries

A page version read performs these steps:

1. collect candidate UUIDs from the page entity, current live page members, and
   `history_page_entity` / `history_parent_child` (using recursive indexed seeks
   and `json_each` batch queries);
2. drive indexed seeks from each candidate UUID to its latest row at
   `version <= target`. Use the same UUID constraint for later rows.
3. if no row exists at or before `target`:
   - if any later row exists at `version > target`, the entity did not exist at
     `target` (because pre-existing entities have a `version = 0` row);
   - if no projection row exists at all, use the current immutable DB value
     because the entity has not changed since projection activation;
4. assemble the parent/child outline directly from resolved rows using
   parent-chain reachability;
5. resolve referenced entities (tags, `block/refs`, embedded `[[uuid]]` page
   references, `logseq.property/created-by-ref`, and reference-valued properties)
   through the same temporal boundary, including node-property value wrappers
   and temporal property definitions annotated via `logseq.temporal/property-refs`.

Preview reads use only the narrow structured columns (`title`, `block_order`,
`parent_uuid`, `outline_excluded`) and skip payload decoding/decompression.
Rich reads decode payloads to derive production-shaped read-only page and block
property areas.

### 3. Paginated remote hydration, E2EE, and reset safety

The sync server exposes:

- `GET /sync/:graph-id/history/page`: page version metadata (including
  `username` from `tx_page`) and activation `baseline-version`. When the last
  checkpoint fills a batch, the following response can contain only the baseline.
- `GET /sync/:graph-id/history/page-projection?page=...&after=...&limit=...`:
  version-boundary paginated projection rows (default `limit = 512`, ~1.5 MiB
  byte cap, returning `has-more` and `next-after`). `after = 0` includes
  `version = 0` baselines; incremental `after > 0` returns newer rows plus
  carry-in state rows for entities newly moved into the page. A first rename
  also supplies the original page state to incremental readers.
- `GET /sync/:graph-id/history/entity-projection?after=...&uuid=...`: batched
  projection rows for referenced entities (bounded reference closure excluding
  structural `block/page` / `block/parent` links).

Each history response reports the synced head. The worker rejects a different
head even on the timeline because an open checkpoint can change authors
without changing its ID. Both projection responses include `open-version`, the mutable checkpoint ID
or zero when there is no open window. Coverage and the next starting point
have different meanings. For example, a worker that has covered transaction
12 with checkpoint 10 still open resumes after 9 when the head advances.
Within a single download it follows the response's pagination cursor.

At the current head, both previews and full reads use the confirmed graph.
For earlier versions the worker gathers page rows and their referenced entities for one server
head, including references from unchanged live members. It decrypts titles
and loads large title objects before publication. Only the initiating graph
generation can publish. Rows, reference metadata, coverage and pruning
belong to one SQLite transaction. A failed request leaves the previous
publication intact. A retry can rediscover references from the first chunk.
A reset invalidates pending requests as well as cached data.

### 4. Read-only UI

The page menu can create the history session before the destination page
mounts. A request serial and session generation discard stale results after
navigation or a jump to Latest. Scrubbing uses lightweight previews until
the pointer settles. The full cache keeps the decoded blocks, raw clipboard
tree, page title and property areas in one entry. Preview rows never inherit
property areas from a different version.

Historical rows use separate rendering IDs and a selection signal that
live mutation commands cannot read. The clipboard resolves the original
UUID only against the temporal tree, including deleted blocks. Returning
to Latest clears the temporal selection and reference metadata.

## Consequences

Checkpoints retain the last value of each changed entity in a five-minute
window. The timeline starts when the projection is enabled. A page read
depends on its members and references. Remote publication holds all pending
rows in memory until the final response and can repeat several requests
after interruption. The server pays for a second transaction on writes so
that a history failure cannot roll back the ordinary journal.

## Validation

- `deps/db-sync`: server unit tests covering `version = 0` lazy baselines,
  5-minute checkpoint coalescing, stripped payload + deflate BLOB round-trip,
  single-`DELETE` retention pruning, move-out/move-back, ownership-only
  `tx_page`, paginated `/history/page-projection` with carry-in rows, and reset
  cleanup;
- `deps/db-worker`: native worker tests covering compact schema/payload
  reconstruction, 5-minute local coalescing, single-`DELETE` pruning, temporal
  as-of reads and reference isolation, paginated remote hydration, E2EE/large
  title handling, and snapshot reset cleanup;
- `deps/ui` + i18n: Web (`js_app`), Native (`logseq_ui_host_native.cmxa`), and
  UI Melange test suites (`test_main`, `test_drive`, `parity_drive_test`,
  `shared_ui_regression_test`), plus `bb lang:validate-translations` and
  `bb lang:lint-hardcoded --git-changed`.
