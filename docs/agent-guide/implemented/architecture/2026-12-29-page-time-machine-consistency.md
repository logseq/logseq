# Page Time Machine consistency and master client interoperability

## Problem

PR #16178 adds sampled page history to refactor/lui. The original implementation can mutate the live graph from a historical selection, report another page's author, publish incomplete remote data, restore data after a reset and scan unrelated history. A history extension must keep existing master clients usable without upgrades.

## Decision

Keep compact temporal rows, lazy version-zero baselines, graph-local SQLite, encrypted title rehydration, virtualized rendering and separate preview and full reads. Separate four responsibilities. The journal owns every accepted transaction. History writers maintain a derived five-minute projection. The worker publishes only complete data for a particular graph generation. A historical view owns its snapshot and copy selection.

### Implementation plan and delivery order

1. **Pin ordinary sync first.** Use master `da145f0ab6bd1383577f0e9474da1ac92de892b1` and PR head `1bfe714e7c`. Exercise the existing client against the candidate service with disposable graphs. Preserve the master wire shapes, transaction IDs, checksum, receipts, graph schema and snapshots. No new required handshake, graph attributes or client capability flag. Cover ordinary sync with projection storage unavailable. The server and worker changes below share this contract.
2. **Server writer and projection API.** In deps/db-sync, use the first contributing transaction as the stable checkpoint ID, keep the actual last contributing transaction per page for attribution, and write only changed entities and affected memberships. Never renumber a whole window. Retain the previous value for a first page rename and a moved entity. Return the server head on all three history routes and the active window boundary on both projection routes. Refresh the mutable checkpoint on head changes. Commit a gap marker alongside the authoritative journal. Run the projection in a second transaction that clears the marker only after the last write succeeds. Fail history explicitly if it cannot be initialized or maintained. Retry setup safely without certifying gaps. Test on a master database, a clean database, same-window cross-page edits and retention.
3. **Local writer and bounded reader.** In deps/db-worker, use the same window and attribution rules. Seek UUID and version indexes from the candidate set, eliminate redundant edge updates and remove unused metadata. Keep live fallback only for known unchanged entities. Verify baseline, moves, deletes, coalescing, pruning, rapid writes and projection query plans with unrelated history.
4. **Remote publication.** Fetch and validate all pages and reference dependencies, including references in unchanged current members. Track graph generation and a consistent server head. Separate the stable resume boundary from coverage. Do not publish partial cursors or prune between chunks. Invalidate stale requests and caches on reset and propagate timeline errors. Test first and later request failures, retry, reset during a response, stale data, renamed references and large titles. Check a small Lean model of publication, interruption and reset against runtime traces. This step consumes the server history contract.
5. **Read-only interface.** In deps/ui, carry the opening request across navigation. Isolate selection from live mutation targets. Keep preview and full snapshot data coherent and scoped to the active session. Clear temporal lookups when returning to live content. Reuse rendering, virtual scrolling, copy, keyboard and pointer interactions. Check the first click from Journals, historical numbering shortcut, copied text, return to Latest and normal editing afterwards in Chrome. Compile both web and native targets.
6. **Integrate and verify.** Run the server suite, worker native history and simulation tests, UI suites, targeted browser journeys, mixed-client sync, model and document checks. Compare query plans and measured scaling on fixed inputs. Measure large graph writes and reads, browser interaction and cache lifetime where the runtime permits. Update ADR 0028 and record evidence and limitations. Keep unrelated ordering and deletion behavior unchanged. Do not rewrite prior commits.

## Alternatives considered

### Reconstruct the graph by replaying the whole journal

Random access would depend on distance from head. Retain the projection and treat it as derived data.

### Advance the cursor after every HTTP response

It would need a second durable queue of pending references, restart recovery and coordination with pruning. Prefer one publication boundary and replay of unpublished work.

### Add exclusions to individual editing shortcuts

Every future mutation would need to detect historical selections. Keep the selection and edit capabilities separate at their source.

### Acceptance criteria

- A master client can upload, pull, edit, disconnect, reconnect and exchange changes with a current client without understanding history. History-only failures do not block ordinary sync.
- Each window has stable identity and page-local attribution. Fresh and incremental reads agree across renames, window boundaries and moves.
- A failed or interrupted load cannot certify an incomplete snapshot. A stale response cannot restore rows or cursors after replacement. The native retention fixture shows both blocks at checkpoint 2.
- Both as-of lookups seek specific UUIDs. Coalescing does not scan every historical edge. Ordinary writes preserve the complete sync journal.
- Historical copy uses old content and historical shortcuts cannot change the current graph. The first menu action opens the panel. Returning to Latest restores live editing.
- The existing server, native worker and UI suites remain green. Evidence identifies any environments not exercised.

## Consequences

- The latest checkpoint can change until its window closes. Refresh that window when the sync head moves. Closed windows stay stable.
- Waiting for complete publication can increase peak memory and retry cost. Limit the retained form and scope, and avoid copying intermediate results.
- Compatibility is measured at the pinned master revision. Do not promise compatibility with future changes or overwrite live user data.
- An unavailable projection must be visible to history readers. Ordinary graph and journal data remain authoritative.

### Verification on 2026-12-29

- **Mixed clients.** Built master at `da145f0ab6bd1383577f0e9474da1ac92de892b1` and the local candidate based on `1bfe714e7c`. The test uses a temporary loopback issuer, encrypted graph and independent client directories. The original PR rejected a master edit during an injected history insert failure. Catching statement errors in the journal transaction still failed under SQLite `RAISE(ROLLBACK)`. The independent projection transaction passed both statement failure and complete rollback checks.
- **Mixed-version follow-up.** The master server created the encrypted graph. The new client downloaded it, edited it and synced with the master client before the server upgrade. The clients exchanged offline changes after upgrade. The test identified the edited page by UUID and retrieved its baseline through the new worker. Both preview and full reads returned the two original titles after an edit containing an emoji.
- **Failure isolation.** One run forced a projection rollback. Another restarted the master server, wrote an edit and upgraded again. The server returned HTTP 503 for incomplete history in each case. A fresh master client downloaded all seven blocks. Master and current clients then edited and deleted each other's blocks. Three clients agreed on the five remaining blocks, transaction 13 and the checksum, with no pending or failed entries. The journal retained entries 1 through 13 and all five original columns. Reproduce with `MASTER_ROOT=/path/to/master node --test worker/history_compat_test.mjs` from `deps/db-sync` after building both revisions.
- **Server.** 320 tests and 5,083 assertions passed on the follow-up run. Tests cover interrupted DDL and backfill, page attribution, unchanged sync writes, projection metadata, root carry-in, pruning and reset. Both 128 MB Node tests passed for large transaction application and a backlog of 3,600 rows over 80 pages. A clean-cache clj-kondo run on the four changed ClojureScript files reported no errors or warnings.
- **Worker.** All 473 native sync tests and 560 selected history, editor and reference simulation cases passed. The native fixture covers interrupted page and entity requests, a stale response at the same graph head after reset, a changed open checkpoint, carry-in across pruning and a live member's reference to a renamed page.
- **UI.** Web and native host builds passed. The UI suites passed with 9,424 checks in `test_main`, one expected failure and no unexpected failures. Chrome with disposable graphs and a controlled worker clock opened the panel on the first Journals action, copied earlier text and a deleted block, blocked numbering, backspace and cut, and restored live editing on Latest.
- **Model.** All 20 files passed `bash deps/db-sync/formal/check.sh Lean` with Lean 4.19.0. The publication model checks the abstract event sequence. The executable tests cover the actual SQL and runtime behavior.
- **SQLite.** In-memory SQLite 3.54.1, one fixed UUID, 11 warm repetitions per query. At 100,000 and 1,000,000 rows the old as-of query took median 6.76 and 69.28 ms. The new query took 0.0018 and 0.0019 ms. The later-row check at one million rows fell from 43.85 to 0.0011 ms. Native query-plan assertions require UUID and version constraints. These microbenchmarks exclude payload decoding, transport and rendering.
- **Scope.** Live Cloudflare deployment, physical desktop interaction, long-running production memory usage and end-to-end frame timing remain unmeasured. Clients on master need no history support. A graph with a durable projection gap requires a fresh snapshot to restart history. The ordinary journal remains usable during this interval.
