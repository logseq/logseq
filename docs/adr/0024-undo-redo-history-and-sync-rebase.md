# ADR 0024: Separate undo history from upload rebase

Date: 2026-12-14
Status: Accepted. [ADR 0025](0025-transaction-undo-redo.md) supersedes the
semantic replay and inverse persistence rules in decisions 1, 3 and 4.

## Context

A local transaction can contribute to an upload, a user's undo stack, both,
or neither. In particular, plugin initialization may need to sync and may
invalidate earlier edits even though it must never become an undo step.
A repeated undo or redo is a new transaction in the same history group.

[ADR 0011](0011-undo-redo-semantic-inverse-op-persistence.md) proposed
semantic inverses for every supported action. [ADR 0012](0012-worker-owned-undo-redo.md)
moved the stack into the worker. The previous worker converted metadata to
wire maps and back, classified the same edit twice and built inverse
candidates that it discarded. This decision refines the replay rules in ADR 0011
and keeps the worker ownership and [client SQLite store](0015-client-ops-and-sync-meta-in-client-sqlite.md).

## Decision

1. Classify an edit once when persisting its transaction. An explicit user
   command may enter history after commit. A compensation inherits its
   source group. Other local writes still participate in sync and invalidate
   overlapping history. Preserve the durable operations used by direct
   replay and upload regardless of session stack membership.
2. Keep transaction data in the client store. A worker stack entry needs
   only the transaction ID, replay policy and cursor information. Use native
   types between worker modules and encode the existing debug and UI
   responses at the boundary. UI-only navigation stays a separate entry.
3. Select one replay path for the whole command. A plain title change can
   invert the committed facts after checking every expected title. A mixed
   batch must cover all its effects. An unsupported step blocks the whole
   action. Keep semantic replay where the operation defines extra behavior,
   including recycling a page, restoring template copies and preserving
   property cardinality. Keep execution-time validation of stored steps.
4. Replay decides which transaction the opposite stack references. For
   guarded title edits, redo inverts the actual undo. Other commands
   replay the original forward steps or transaction. A successful redo supplies the
   next undo with its newly committed transaction ID. A refused action
   creates no opposite entry and never consumes another command.
5. History requires valid targets. Only upload rebase may relocate a pending
   insertion after its anchor disappears. Retain the dependency index,
   original data on rebase, fragment receipts and failed rows. Preserve the
   existing SQLite schema, journal protocol and atomic commit boundaries.

## Alternatives and consequences

Replaying only datoms would remove inverse construction. In a controlled
run at `705dc9f6cf`, forcing this path failed four of 66 worker history
tests. Undo of page creation bypassed recycling, repeated template redo
changed entity identity behavior, and two schema cases lost their guards.
The other 62 passes alone cannot justify changing the policy for those
operations. Likewise, matching just the current value misses a peer write
that changed the value and then restored it.

An experiment that omitted inverses for all writes outside the session
stack failed six of 412 sync tests. Direct outdents, page deletion,
hard deletion and persisted replay depend on those inverses. Keep reverse
transaction facts for recovery. When undoing a template, reuse its supplied
inverse to preserve copied identities. Otherwise derive the inverse from
the committed effects first. Only prepare a supplied fallback when the
operation allows it and derivation produced no steps. In particular, an
insert replacing an empty block cannot use that fallback.

[Session history](../../deps/db-worker/lib/history_stack.ml) is bounded
and is lost on restart. [Replay](../../deps/db-worker/lib/sync_replay.ml)
takes an explicit history or upload mode. [The worker API](../../deps/db-worker/lib/undo_redo.ml)
returns the existing editor response and chronological debug view. These
modules call each other directly. No callback registry or inline transaction
copy is needed.

## Verification

Exercise user edits, automated writes, mixed batches, repeat undo and redo,
stale anchors, collaborator edits after undo and SQLite reopen. Verify
both successful round trips and refusal without data loss. Run the native
worker, sync and simulation suites and the UI history tests. The
[Lean and Veil checks](../../deps/db-sync/formal/README.md#exhaustive-checks-and-bounds)
cover the conflict and recovery model. Runtime tests check the code that
maps actual transactions into that model.
