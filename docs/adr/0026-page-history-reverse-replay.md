# ADR 0026: Whole-DB Logical History with Reverse DataScript Replay

Date: 2026-12-15
Status: Accepted

## Context

Logseq needs user-visible page history on the `refactor/lui` architecture. The
history must be efficient enough for large graphs and must use DataScript rather
than duplicate graph state in an ad hoc format.

Existing undo/redo and client-op state are not durable page history:

- undo/redo records semantic inverse operations for user actions, but it is an
  editing feature rather than a complete retention-bound version history;
- confirmed client ops are eventually cleaned up because they are a sync
  outbox;
- DataScript storage tails compact and are not a durable full transaction
  journal.

The server-side sync journal already stores normalized forward transaction
payloads in `tx_log`. That journal is useful for forward sync replay, but it is
not sufficient for time travel. Normalization compacts entity deletion into
`retractEntity` and then removes concrete datoms belonging to or referencing
the retracted entity because they are redundant forward. Those removed datoms
are exactly the data required to recreate a deleted entity when moving backward
in time.

Page-only history is also not a sound canonical model. Blocks move between
pages, blocks entering a page can have prior datoms outside the page-filtered
delta, and blocks reference tags, properties, assets, and other entities outside
their own page. Reconstructing a correct page closure from page-filtered data
would require complex membership-dependent backfill and would still duplicate
unchanged content in page snapshots.

DataScript already provides the central efficiency mechanism needed for
history: immutable database values use persistent indexes with structural
sharing. Reconstructing an old database value does not copy the full graph.

## Decision

Implement **whole-DB logical history** as the canonical history model. Page
history is a filtered read-only view over that whole-DB history, not an
independently reconstructed page state.

### 1. Persist exact reverse transaction data at journal append time

Every logical history row must contain enough information to move backward by
exactly one transaction. Generate reverse transaction data when the transaction
is applied, while `db_before`, `db_after`, and the full factual
`tx_report.tx_data` are still available.

Use the existing reverse-data generation logic conceptually:

1. reverse the factual tx datoms in reverse order;
2. invert each datom's added flag;
3. normalize entity references to stable lookup refs such as
   `[:block/uuid uuid]`;
4. preserve reconstructive entity recreation data for deletion.

Do not derive inverse data later from the compact normalized forward payload.
That payload is lossy for entity deletion and delete/recreate boundaries.

The sync journal shape should be extended with a reverse payload beside the
forward payload, for example:

```sql
tx_log (
  t integer primary key,
  tx text not null,
  reverse_tx text,
  created_at integer,
  outliner_op text,
  tx_id text,
  username text
)
```

The optional `username` is attribution metadata captured from the authenticated
sync request context. It is display metadata only: it must not affect replay,
ordering, checksums, or retention. Rows written before attribution was added
may have no username.

Local-only graphs should use the same logical journal shape in dedicated local
history storage. History rows must not be written into the canonical graph as
blocks or entities because that would pollute sync, export, checksums, queries,
and writes.

Reverse payload storage cost is intentional. Ordinary creates and updates have
reverse data approximately proportional to their factual delta. Entity deletion
must store reconstructive inverse data; otherwise deleted content cannot be
restored correctly. A later optimization may derive simple inverse rows on
demand and persist explicit inverse payloads only for lossy rows, but that is
not the first correctness-oriented design.

### 2. Reconstruct history by reverse replay from the current immutable DB

To reconstruct version `v` from head `h`:

1. pin the current immutable DataScript `db` value;
2. fetch journal rows `(v, h]` newest-first;
3. apply their reverse payloads to the immutable DB value;
4. read the resulting historical DB through normal DataScript query, pull, and
   entity APIs.

Historical reconstruction must be memory-only and read-only. It must not
transact into the live client conn, must not reset the live graph, and must not
write tails or roots to graph storage. Prefer pure `with_tx`-style application
over immutable DB values or a temporary conn detached from storage.

Because DataScript values are immutable and persistent, reconstructed versions
share most index structure with the current DB. Reverse replay pays for the
replayed transaction data, not for copying the whole graph.

### 3. Batch reverse rows for random access

The correct baseline is one `with_tx` per journal row. For random access,
reverse rows should be merged into bounded batches before application.

Use a batch size on the order of thousands of journal rows as the initial
implementation target. Validation showed that batching significantly reduces
CPU cost, while unbounded full-window merging increases peak memory. A batch of
about 2,000 journal rows preserved most of the full-merge benefit with lower
peak memory in the benchmark harness.

Batching is an optimization, not a correctness shortcut. Before production use,
property or fuzz tests must prove that batching preserves lookup-ref, tempid,
unique-constraint, and operation-order semantics. Rows containing
transaction-scoped tempids must not be merged across transaction boundaries
unless they have first been rewritten to stable lookup refs.

### 4. Keep page history as a derived timeline view

Page history must not decide correctness. It only determines which versions may
have affected a page.

Maintain a derived index shaped like:

```sql
history_page_index (
  page_key text not null,
  version integer not null,
  tx_id text,
  primary key (page_key, version)
)
```

Populate the index from the final transaction report after outliner pipeline
expansion. Include both source and destination pages for moves. Timeline lookup
must be indexed, `O(log H + k)`, rather than a journal scan.

For strict E2EE graphs, do not expose raw page UUIDs unnecessarily. Prefer a
client-side page timeline index or an opaque keyed page token. Reverse payloads
contain the same encrypted values as forward payloads, but a server-side page
index can still expose page-level edit frequency.

### 5. Bound retention by time

History retention is bounded to at most one year. Rows older than the retention
window may be pruned. Pruning must retain journal contiguity inside the retained
window and must not change the live graph.

The initial product target used for validation is 365 days at 200 transactions
per day, or 73,000 journal rows. This is a benchmark workload rather than a
fixed transaction-count limit: the actual retention rule is time-based.

### 6. Cache reconstructed versions in memory

While the user navigates history, cache a small chain or sparse set of
reconstructed immutable DB values. Adjacent versions share most persistent
index structure, so this cache is much cheaper than copying page or graph
snapshots.

This cache is memory-only and requires no storage-format or GC change.

### 7. Defer persistent checkpoints and GC changes

Do not make persistent checkpoints or multi-root GC a prerequisite for the
first implementation.

Current-head reverse replay does not require old storage roots. GC becomes
relevant only if the system later persists DataScript checkpoints that reference
older immutable index nodes. If deep-history random access remains too slow
after batching and memory caching, checkpoints can be added as a bounded-replay
optimization at that point.

### 8. Keep restore out of scope

The first version of history is read-only. Do not blindly write historical raw
datoms into the live DB.

A future restore feature should reconstruct old and current DB values, compare
stable entities, and generate semantic outliner operations or normalized
lookup-ref transactions as one explicit restore transaction.

## Validation already performed

### Correctness probe

A scratch native probe constructed a 205-transaction history covering:

- block creation;
- title edits;
- moving a block across pages;
- deleting and recreating the same UUID in one transaction;
- deleting the block again;
- 200 additional title edits.

For target versions, both per-row reverse replay and merged reverse replay
matched the original semantic state and canonical sync checksum. The live conn
remained unchanged.

This validates the core model but is not a complete proof of merge semantics.
A full property or fuzz test is still required before production batching.

### One-year performance probe

The retained `scratch-history-large-year-benchmark` constructs:

- 365 days × 200 transactions/day = 73,000 journal rows;
- one title edit per transaction;
- 146,000 factual transaction datoms and 146,000 reverse items;
- 10,000-block and 50,000-block graph variants;
- narrow and wider edit locality;
- pure immutable `with_tx` replay.

All target versions matched canonical sync checksums. Process CPU timings,
excluding checksum verification, were approximately:

| Replay distance | Rows replayed | Per-row CPU | Merged CPU | 2,000-row chunks CPU |
| --- | ---: | ---: | ---: | ---: |
| 1 day | 200 | tens of ms | ~7–11 ms | ~7–11 ms |
| 30 days | 6,000 | ~0.8 s | ~0.23–0.34 s | ~0.23–0.26 s |
| 365 days | 73,000 | ~7.0 s | ~3.7–4.3 s | ~4.4–5.5 s |

The cost scaled primarily with replayed transaction and datom count, not total
graph size. The 50,000-block merged one-year replay was about 4.3 s CPU versus
about 3.7–3.8 s on the 10,000-block graph. Spreading edits across 5,000 blocks
rather than 200 blocks did not materially change replay cost.

Process-level peak RSS includes fixture construction and retained reverse rows,
so it is not a product memory estimate. In the 10,000-block harness, the
no-replay baseline peaked around 120 MB, merged replay around 197 MB, per-row
replay around 205 MB, and chunked replay around 140 MB. On the 50,000-block
graph, peak RSS was around 349 MB because the graph fixture dominated memory.

The benchmark used simple title edits in an in-memory fixture. It did not
include SQLite storage reads, journal decoding, page query/rendering, or mixed
create/delete/property workloads. Those measurements remain required before the
production implementation is finalized.

## Efficiency contract

The design must preserve these properties:

- writing history adds one journal row per logical transaction, plus its
  reverse payload;
- no page copies or whole-DB copies are written;
- page timeline lookup is indexed and bounded;
- recent-version reconstruction cost is proportional to replayed transaction
  data rather than total graph size;
- cold start is unchanged because history reconstruction is lazy;
- no full journal scan is required for a page timeline;
- no full DB scan is required for ordinary historical reconstruction;
- reconstructed historical DB values share persistent index structure with the
  current DB.

## Alternatives considered

### Page-only history

Rejected as the canonical model. It cannot reliably reconstruct entities that
move into a page, time-dependent page membership, or references to entities
outside the page without complex backfill. It also duplicates unchanged content
when implemented as page snapshots.

Page filtering remains useful as a timeline index, but not as the source of
truth for reconstructed state.

### History entities inside the canonical graph

Rejected. Writing history entries as graph blocks or entities would amplify
writes, pollute sync and export, affect checksums, and expose implementation
state to ordinary graph queries.

### Inverting the existing compact forward journal

Rejected because it is impossible in general. The compact forward journal is
correct for forward synchronization but loses the concrete datoms needed to
invert entity deletion.

Exact reverse data must be generated when the original transaction report is
still available.

### Transacting history into the live client conn

Rejected. Historical reconstruction must not mutate, reset, or corrupt the live
graph. History uses immutable memory-only DB values instead.

### Persistent checkpoints first

Deferred. Checkpoints can bound deep random access, but they add root retention
and GC complexity. Reverse replay already satisfies correctness and performs
well for recent history. Checkpoints should be introduced only if worst-case
deep access remains unacceptable after batching and memory caching.

### Using client ops or undo/redo as page history

Rejected. Client ops are a sync outbox and are cleaned up after confirmation.
Undo/redo is an editing feature with UI state and semantic operation semantics,
not a complete retention-bound version history.

## Consequences

Positive consequences:

- page history can reuse normal DataScript query and rendering behavior;
- reconstruction is correct across moves, references, deletion, and recreation;
- recent-history access is fast enough for interactive use in the validated
  workload;
- no first-version storage-format or GC migration is required;
- local-only and synced graphs can share the same logical architecture.

Costs and constraints:

- the journal must store additional reverse payloads;
- deletion inverse payloads are reconstructive and therefore larger than the
  compact forward representation;
- direct random access across a full one-year high-write window is multi-second
  in the current benchmark;
- batching requires additional semantic validation before production use;
- SQLite-backed and mixed-workload performance validation is still required;
- restore semantics intentionally remain out of scope.

## Implementation phases

1. Persist reverse transaction data at journal append time.
2. Implement memory-only reverse replay against immutable DB values.
3. Add property or fuzz coverage for create, update, move, delete,
   delete/recreate, lookup refs, tempids, unique constraints, and batching.
4. Add the derived page timeline index.
5. Render read-only historical pages from reconstructed DB values.
6. Add retention pruning and small in-memory version caches.
7. Extend benchmarks to SQLite-backed storage, journal decoding, mixed
   transaction workloads, and page rendering.
8. Consider persistent checkpoints only if deep random access remains a product
   problem after the previous steps.
