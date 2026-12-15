# ADR 0025: Undo the last committed transaction

Date: 2026-12-14
Status: Accepted

## Context

An editor command can save a buffer, replace an empty target, generate
template copies and assign properties in one commit. Reconstructing a
second command from the result requires an inverse for every operation
and a rule for composing those inverses. Redo can diverge if it consults
a changed template or reuses the original command after undo.

The worker already stores normalized changes in both directions for
sync recovery. The [session stack](../../deps/db-worker/lib/history_stack.ml)
knows which commit the user wants to undo. This decision supersedes the
semantic replay rules of [ADR 0011](0011-undo-redo-semantic-inverse-op-persistence.md)
and [ADR 0024](0024-undo-redo-history-and-sync-rebase.md).

## Decision

1. Keep explicit user opt-in and whole-command admission. Unknown or disabled
   steps prevent replay of the entire batch. Background writes can invalidate
   history without becoming undo steps.
2. Read the operation kind, normalized facts and reverse facts from the
   [client store](../../deps/db-worker/lib/sync_client_op.ml). Check the row
   direction and conflict status. Only an undo commit can supply a redo.
   Keep the nullable inverse command column in the [SQLite schema](0015-client-ops-and-sync-meta-in-client-sqlite.md).
   No code reads or writes its contents in production.
3. For a plain title edit, check all expected titles and ignore old timestamps.
   For structural edits, resolve references and stage the complete reversal
   on a temporary connection. Preserve copied UUIDs and repair descendant
   page links. Derive placement dependencies from both graph snapshots.
   Local numeric entity IDs can change across transactions.
4. Preserve the recycle bin for standalone page creation. Refuse a page
   reversal that would recycle only part of the transaction. Reject missing
   references, unsafe cardinality narrowing and oversized split-graph
   commands. A refusal leaves the graph unchanged and creates no opposite step.
5. After success, push the ID of the actual compensation onto the opposite
   stack. A remote write to a dependency invalidates the whole history
   group, including pending compensations. Independent updates can proceed.

## Upload and recovery

Forward commands still let the uploader rebase an original insertion or
move a template copy away from a deleted target. For a combined editor
save and template, the uploader needs this distinction to preserve the
surviving copies. Compensations never supply commands for rebase.
The worker keeps transaction facts for recovery, including for actions
outside the session stack. Restart still clears the session stack.

## Verification

The worker tests corrupt upload payloads before repeated title and template
round trips. They also check refusal of a stale redo ID, a partial page
reversal and a missing reference in a batch. The [preservation suite](../../deps/db-sync/formal/README.md#undo-and-redo-preservation-study)
covers collaboration, restart and offline schedules. Lean checks arbitrary
round trips of independent fields. Veil checks bounded interleavings,
including source edits and intervening writes that restore an old value.
The models assume accurate dependency tracking and atomic commits.
