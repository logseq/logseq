# ADR 0028: Page Time Machine with a Compact Temporal Entity Projection

Date: 2026-12-29
Status: Accepted

## Context

Read-only page history via whole-database reverse transaction replay preserves
canonical whole-DB semantics, but random-access latency scales with distance
from head and cannot sustain a Time Machine interaction in which the user drags
continuously from the newest version to the oldest one.

The Time Machine requirements are stricter:

- dragging must update the visible page continuously without jank;
- random access must not depend on replaying the whole database journal;
- server and client storage must stay compact and proportional to changed
  entities rather than duplicating full entity payloads on every transaction;
- server and client implementations must stay simple, with one shared data
  model and no complex compaction pipeline;
- history remains strictly read-only and must never mutate or reset the live
  graph.

## Decision

Use a **compact, sampled transaction-time temporal entity projection** as the
Time Machine data model. Do not reconstruct or replay a historical DataScript
database for page history reads.

### 1. Compact 10-column schema with uniform `version = 0` baselines

Store changed entity states in `history_entity_version` using a single 10-column
schema shared by the sync server (`deps/db-sync`) and the worker's client-ops
SQLite store (`deps/db-worker`):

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
- **5-minute checkpoint coalescing**: history is not stored for every
  transaction. Both the sync server and local worker coalesce edits within a
  5-minute sampling window (`300_000 ms`), keeping each affected entity's latest
  state in the active window (and preserving any `version = 0` pre-history
  baseline from the entity's first touch). Rapid typing or batch edits therefore
  produce at most one checkpoint per 5-minute interval.
- **Stripped payloads**: `compact-temporal-payload` strips attributes already
  stored in structured columns (`:db/id`, `:block/uuid`, `:block/title`,
  `:block/order`, `:block/page`, `:block/parent`) as well as `:block/updated-at`.
  Pure text blocks store `payload = NULL`. Rich reads reconstruct the full
  wildcard pull map from columns + stripped payload.
- **Transparent raw-deflate BLOB compression**: `title` and `payload` values
  exceeding the compression threshold are stored as raw-deflate SQLite `BLOB`s
  only when compressed bytes are smaller than plain text; reads transparently
  decompress `BLOB`s and pass `TEXT` through unchanged.
- **Ownership-only `tx_page`**: `tx_page(t, page_uuid)` records only page
  ownership derived from the modified entity and its `:block/page` /
  `:block/parent` links. References (`:block/refs`, `:block/tags`) do not
  contaminate referenced pages' timelines with unrelated versions.

### 2. Resolve page versions with indexed as-of queries

A page version read performs these steps:

1. collect candidate UUIDs from the page entity, current live page members, and
   `history_page_entity` / `history_parent_child` (using recursive indexed seeks
   and `json_each` batch queries);
2. select each candidate UUID's latest row at `version <= target`;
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
  `username` from `tx_log`) and activation `baseline-version`.
- `GET /sync/:graph-id/history/page-projection?page=...&after=...&limit=...`:
  version-boundary paginated projection rows (default `limit = 512`, ~1.5 MiB
  byte cap, returning `has-more` and `next-after`). `after = 0` includes
  `version = 0` baselines; incremental `after > 0` returns newer rows plus
  carry-in state rows for entities newly moved into the page.
- `GET /sync/:graph-id/history/entity-projection?after=...&uuid=...`: batched
  projection rows for referenced entities (bounded reference closure excluding
  structural `block/page` / `block/parent` links).

The worker hydrates remote pages incrementally into client-ops SQLite, decrypts
E2EE `block/title` / `block/name` fields and large-title objects before caching,
and prewarms referenced entities and assets on Time Machine open. Graph reset /
import (`reset-import!`, `<reset-graph-storage!`) and client snapshot install
clear all historical tables and watermarks so stale rows never leak across
snapshots.

### 4. Smooth read-only Time Machine UI on LUI

The Time Machine control mounts inline at the bottom of the current page:

- **Continuous scrubbing without thrashing**: pointer drags update the scrubber
  synchronously and throttle/coalesce preview requests (`latest-request-wins`).
  Dragging to the latest version cancels in-flight requests cleanly. Quick
  `Latest` / `Oldest` jumps and `Escape` (clear selection first, then close
  Time Machine) provide keyboard and pointer ergonomics.
- **Virtualized production rendering**: historical blocks render through the
  production `Tree` and `Properties_area` components in read-only mode
  (`editable = false`, `read_only = true`), with virtualized flat rows,
  owner-scoped temporal inline reference caching, and static temporal property
  surfaces (including re-rendering when only properties change while title is
  unchanged).
- **Temporal selection and copy**: historical block selection uses a dedicated
  `"history"` scope, exports Markdown/HTML and structured Logseq clipboard data
  directly from temporal rows (supporting blocks deleted from the live graph),
  and blocks cut/mutation commands.
- **LUI & theme compliance**: uses `Ui_theme.Semantic` tokens, `reactive` props
  (no direct `dyn` calls, no leaked signals), full i18n dictionary coverage, and
  shared Web + Native (`logseq_ui_host_native`) builds.

## Consequences

Positive:

- random-access latency is independent of distance from head;
- server storage per entity is drastically reduced compared to per-transaction
  full-payload + per-row baseline storage (via 5-minute checkpoint coalescing,
  uniform `version = 0` baselines, stripped payloads, deflate BLOB compression,
  and deduplicated edge tables);
- retention pruning requires a single `DELETE` without copying baseline columns;
- page timelines are no longer polluted by incoming `:block/refs` or
  `:block/tags` edits on other pages;
- history reads are strictly read-only, paginated, E2EE-compatible, and isolated
  from the live graph.

Negative and accepted:

- edits within a 5-minute window coalesce into one checkpoint rather than
  preserving every individual keystroke/transaction;
- exact history starts at projection activation rather than graph creation for
  existing graphs;
- temporal property surfaces are intentionally read-only and approximate some
  edit-time picker/policy metadata.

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
