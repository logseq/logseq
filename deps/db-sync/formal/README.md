# RTC verification

Run these commands from the Logseq repository root. Use the Lean 4.19.0 executable for the standalone proofs.

```sh
formal_dir="$PWD/deps/db-sync/formal"
lean_419=/path/to/lean-4.19.0/bin/lean
for proof in "$formal_dir"/*.lean; do
  "$lean_419" "$proof" || exit 1
done
```

The Veil models use Lean 4.35.0. Install the [Veil build prerequisites](https://github.com/verse-lab/veil/blob/00a1f980bd46bf3f039d355db141183d05797e9f/README.md#build), then build the pinned revision in a separate checkout. Elan selects the toolchain from Veil's `lean-toolchain` file.

```sh
veil_dir=/absolute/path/to/veil
git clone https://github.com/verse-lab/veil.git "$veil_dir"
git -C "$veil_dir" checkout --detach 00a1f980bd46bf3f039d355db141183d05797e9f
(
  cd "$veil_dir" && lake build Veil || exit 1
  for model in "$formal_dir"/veil/*.lean; do
    lake env lean "$model" || exit 1
  done
)
```

Model checks with `veil.violationIsError false` reproduce failures in earlier protocol variants. The other checks require the reachable states in each specified instance to satisfy its invariants.

## Undo and redo preservation study

**Implementation first.** The native simulation reproduced a destructive
schedule on `979066d187`. Alice inserts a block, Bob adds a child and Alice
undoes the insertion. Both clients and the simulated server lose the child.
A second example starts with a shared title. Alice edits it, Bob replaces it
and Alice undoes her edit. All three replicas return to the original title.
Convergence alone misses both failures.

This study changes test fixtures only. Run the standalone proof and both
Veil instances using the toolchains above. Run the native experiments from
`deps/db-worker` with the worker's OCaml dependencies installed.

```sh
opam exec -- dune build test/native/test_db_native.exe test/native/test_db_sync_sim_native.exe
native=_build/default/test/native
"$native/test_db_native.exe" test '^undo-redo$'
"$native/test_db_sync_sim_native.exe" test history-study

# Negative controls. Both commands intentionally report failing assertions.
LOGSEQ_HISTORY_LOCAL_DATOMS=1 "$native/test_db_native.exe" test '^undo-redo$'
LOGSEQ_HISTORY_BASELINE=1 "$native/test_db_sync_sim_native.exe" test history-study
```

| Experiment | Passing at the study revision | What it exercises |
| --- | --- | --- |
| Existing undo group | 63/63 | Current recording, replay, UI and metadata assertions |
| Local datom inversion | 56/63 | Reverse the actual report and invert the resulting report for redo |
| Existing worker in preservation schedules | 5/16 | The two losses above, overlapping writes, offline queues and controls |
| Guarded prototype on the same schedules | 16/16 | Preserve foreign changes and retain blocked local rows |

### Where the complexity comes from

[`persist_local_tx`](../../db-worker/lib/sync_apply.ml) stores normalized
and reversed data together with forward and inverse outliner operations.
[`apply_history_action`](../../db-worker/lib/sync_replay.ml) selects semantic
operations or a transaction, and [the stack](../../db-worker/lib/undo_redo.ml)
rebinds the action after redo. Display replay consumes pending data while
upload rebase can rewrite that data. A previous inverse can disagree with
the actual change. A disconnected synced graph still has this outbox.

The [local experiment](../../db-worker/test/native/test_undo_redo_native.ml)
changes replay only. It leaves recording and metadata assertions intact.
The seven failures involve page recycling, template validation or identity,
and property deletion or cardinality. The numbers measure test cases, not
the fraction of user actions supported. Local entity IDs only have meaning
on that connection. Sync normalization also filters some attributes and
can collapse retractions to an entity deletion.

### Candidate boundary

Keep one worker history per editing origin. Group committed changes at user
action boundaries. Store the actual before and after values for touched
fields, with stable UUIDs for synced identities and references. Keep cursor
metadata separate. Apply the same conditional compensation for undo and redo.
Only push the opposite of a successful commit. Ignore remote operations for
recording, but invalidate overlapping entries in both stacks on foreign
writes, even if the value later matches again.

A whole-graph history reset on every peer write would also avoid stale
replay but would break the independent-child case. A server-side version
check can enforce the same field guard only if it checks the version that
the original edit observed. Using the latest version at undo time would
authorize overwriting the very peer edit that needs protection.

The [simulation](../../db-worker/test/native/test_db_sync_sim_native.ml)
tracks one title or insertion. A title edit can coexist with a new child.
Reversing an insertion requires stronger checks because deleting a parent
can also delete another person's work. The prototype delegates an untouched
insert to the existing worker. It writes titles through the outliner and
checks the journal again before upload. Own receipts settle matching IDs.
It marks conflicting unconfirmed rows failed and keeps unrelated uploads.
The assertions compare both clients and the server, then reopen the outbox
after cleanup and compare the retained forward and inverse payloads.

The existing server [rejects stale prefixes](../src/logseq/db_sync/worker/handler/sync.cljs).
This closes the interval between checking and sending only if a retry checks
overlap again. Never infer that a missing reply means an unsent operation.
The current [conflict table](../../db-worker/lib/sync_client_op.ml) replaces
earlier values for a field, so it cannot serve as a recovery log.

### Verification limits

* [Lean](UndoRedo.lean) proves scalar round trips, isolation of unrelated
  keys and rejection of any list of changes predating a peer write. The
  revision abstracts complete observation of foreign writes to that key.
* [Veil](veil/UndoRedo.lean) explores one queued compensation with up to
  two peer writes, retries, restart and receipt settlement (54 states).
  A second instance covers one insertion, a child and a sibling (21 states).
  Executable negative controls reproduce stale replay, equal-value overwrite
  and cascading deletion. Positive traces require useful work to succeed.
* The models assume a complete ordered prefix and atomic outbox decisions.
  The fixture checks SQLite reopen after settlement. It does not implement
  crash-safe grouping across rows, split receipts, snapshot replacement,
  arbitrary subtree dependencies or user-facing recovery. Production work
  needs durable recovery of **both** versions and their dependencies before
  retiring pending data, plus crash tests at every persistence boundary.
  Keep complex actions out of automatic compensation until those checks pass.
