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

### Cases excluded from automatic undo and redo

A detected dependency conflict stops the command without pushing an opposite
action. The next keystroke can address an older entry. A pending compensation
can also become unsafe after reconnect. The table describes the safety boundary.
The verification section lists which cases have executable checks.

| Intervening event | Pause | Still eligible |
| --- | --- | --- |
| Block deleted, recycled or replaced | Actions needing that identity, including implicit resurrection | Changes to independent blocks |
| Peer writes the same field, even if the value returns to its original text | Undo and redo of that field, including character-level merging | Independent fields on the same block |
| Block moved or reordered | Prior placement changes, missing parents or anchors, cycles | A standalone title change on a live block |
| New child, reference, edit or move on an inserted block | Removal that would erase or detach later work | Removal of a verified untouched insertion |
| Property or referenced value deleted or recreated under the same name | Writes relying on the old identity | Independent properties |
| Type, cardinality, allowed values or constraints changed | Old value replay and schema migration reversal | Changes independent of that schema |
| Partial template, cut/paste, page recycling or cascading delete | A compound action with any unsafe dependency | A separately committed independent action |
| Missing receipt, partial upload, journal gap or replaced snapshot | Automatic replay until the accepted prefix and dependencies are known | Actions verified against a complete prefix |

A newer server cursor alone does not invalidate redo. Suppose Alice undoes
a title edit. If Bob moves the block, redo can resolve its UUID and restore
only the title. If Bob edits that title, the old redo must stop. Check both
when executing redo and when uploading a redo performed offline. For plain titles, invert the committed report and retain the original
dependency baseline across retries.

### Reproduction

**Implementation first.** The native simulation reproduced a destructive
schedule on `979066d187`. Alice inserts a block, Bob adds a child and Alice
undoes the insertion. Both clients and the simulated server lose the child.
A second example starts with a shared title. Alice edits it, Bob replaces it
and Alice undoes her edit. All three replicas return to the original title.
Convergence alone misses both failures.

The study revision `cb7a7c4006` includes the experimental switches and
negative controls. Plain datom inversion passed 56 of 63 local cases. The
exceptions involved recycling, template identities and property schema.
The original worker passed 16 of 38 preservation schedules and the guarded
prototype passed 38. The current tests use the production worker directly.

### Worker behavior

* The [editor](../../ui/src/editor/outliner_ops.ml) marks user commands
  explicitly. [History](../../db-worker/lib/history_stack.ml) requires both
  locality and this opt-in. Unmarked SDK calls, initialization, automatic
  journal creation and sync repairs do not consume undo or clear redo.
  Their overlapping writes still invalidate older actions. A manual template
  command includes the saved buffer and all generated blocks in one entry.
  Redo uses the saved copy even if the template text subsequently changes.
* [Operation policy](../../db-worker/lib/outliner_op.ml) distinguishes
  upload commands, data changes and disabled actions. New unclassified
  steps block the whole action. Property names are data. They do not need
  registration. A mixed property batch uses the complete transaction.
* [Replay](../../db-worker/lib/sync_replay.ml) checks every title in a plain
  edit against one live snapshot before committing. It ignores old timestamps.
  Structural edits stage reverse facts on a temporary connection. A standalone
  page creation goes to the recycle bin. If recycling would omit another
  subject, the entire undo is refused. Each opposite step uses the actual
  compensation ID. The session stack stores a transaction ID, policy and
  cursor positions. [ADR 0025](../../../docs/adr/0025-transaction-undo-redo.md)
  describes the boundary between history and upload rebase.
  Missing durable records, partial block selections and missing placement
  targets stop the command before commit.
  An action above the upload datom cap on a split graph is refused.
* [Dependencies](../../db-worker/lib/sync_apply.ml) use UUIDs, fields,
  placement, lifetime, references and property identifiers. A definition
  can be recreated with the same UUID. Invalidation persists across a write
  followed by a restoration, even when the current value looks unchanged.
  A peer write also protects the ancestor chain on the display and the
  confirmed graph. This prevents a second undo from erasing an edited
  descendant after the first undo was blocked or already queued offline.
  Acknowledged parent and fragment IDs distinguish own echoes from peer
  writes. Recovered journal rows participate before the processed cursor moves.
* [Client storage](../../db-worker/lib/sync_client_op.ml) links a transaction
  and its compensations by `history_id`. Inspect `client_ops` rows with
  `history_blocked = 1` for the normalized, original (if rebased) and reverse
  data. An unsafe pending group leaves the upload queue with `failed = 1`.
  Confirmed fragments are retained in `history_receipts`. Ordinary cleanup
  preserves blocked rows. A repair snapshot lacks intervening writes and
  therefore blocks prior settled history and unconfirmed compensations.
  Pre-upgrade pending compensations without a dependency set are also retained
  for manual recovery.

### Running the checks

Run the Lean and Veil commands above. From `deps/db-worker` run

```sh
opam exec -- dune build test/native/test_db_native.exe test/native/test_db_sync_native.exe test/native/test_db_sync_sim_native.exe
native=_build/default/test/native
"$native/test_db_native.exe" test '^undo-redo$'
"$native/test_db_sync_native.exe" test sync-failure-recovery 12-24
"$native/test_db_sync_sim_native.exe" test 'history-(properties|preservation|interleavings)'
```

The [simulation](../../db-worker/test/native/test_db_sync_sim_native.ml)
checks replica contents and pending rows, including 300 generated schedules
that vary sync points. [Recovery tests](../../db-worker/test/native/test_db_sync_native.ml)
interrupt a fragmented undo at the graph checkpoint, outbox and processed
cursor, then reopen both SQLite stores and redeliver the journal.

To replay the three-client offline subtree regression, run from
`deps/db-worker` after the build above.

```sh
DB_SYNC_SIM_SEED=20364161 DB_SYNC_CHAOS3_SEEDS=1 "$native/test_db_sync_sim_native.exe" test db-sync-sim 31
```

The random schedule exposed a stale page in the simulated server after
a cross-page move and an offline subtree insert. The reduced case needs
no undo. The destination is a lookup ref and the new child refers to its
parent by a string tempid. Both the simulator and the
[server test](../test/logseq/db_sync/tx_sanitize_test.cljs) check the
resulting hierarchy. The formal models abstract away these wire encodings.

### Exhaustive checks and bounds

[JointHistory](veil/JointHistory.lean) starts after a user inserts a parent
and applies a template. It combines the following dimensions in one search.

| Dimension | Bound |
| --- | --- |
| Local history | Parent and template commands, one in-flight template action plus one queued opposite or parent undo |
| Shared graph | One generated subtree, one property value and a separate sibling |
| Other writers | One collaborator, up to two title writes, one move, deletion and child addition, one automatic plugin expansion |
| Property | One deletion and recreation, up to two schema changes |
| Transport | Two upload fragments, five journal stages, seven upload stages, restart and reconnect |

The checker follows all enabled transitions to a fixed point with no
trace-length cutoff. It checks 13 safety conditions, including preservation
of later writes, ancestor safety, fragment receipts, atomic completion and
the processed cursor. A second breadth-first traversal uses full state
equality for deduplication. Both visit **65,837** reachable states. The
second traversal counts **380,835** labelled edges and a maximum shortest
distance of **38** from the initial state. Cycles allow longer traces.
Two negative controls disable ancestor protection and schema protection
separately. Positive schedules exercise useful undo and redo, queued
opposites, unrelated updates and recovery.

The worker simulator also executes every legal sequence of one to four
undo/redo requests for the two insertions, interleaved with the ordered
events peer edit, peer publish and local pull. There are 1, 2, 2 and 4
legal key sequences at the respective lengths. Placing the three events
in each sequence yields 4 + 20 + 40 + 140 = **204 schedules**. Each checks
the live replicas and reopens the client store after cleanup.

### Verification limits

* [Lean](UndoRedo.lean) proves scalar round trips, isolation, stale history
  rejection over peer traces and batch preflight for independent fields.
  Repeated batch inversion restores the committed images after any number
  of complete undo/redo pairs.
  The tree lemma proves preservation of every edge on a covered ancestor
  path for arbitrary path lengths and deletion sequences. It assumes all
  path nodes are protected. The witness may come from the confirmed graph
  alone when the local display has already hidden the child. The lemma
  models edge removal with a fixed protected set. It does not prove that
  the worker discovers every path after a move.
  The receipt lemmas assume an acknowledged prefix and an accurate
  conflict predicate on the remaining items.
* [Veil](veil/UndoRedo.lean) explores a queued compensation (54 states),
  structural dependencies (21), identity and schema (48), fragmented
  receipt recovery (42), undo of separately inserted parent and child
  blocks (12), and repeated template compensation (12). The last model
  includes counterexamples for rereading a changed source and checking
  only the current value. These finite instances assume ordered delivery
  of a complete prefix and atomic individual checkpoints.
* The joint model abstracts the journal to one outstanding window. It
  models an accepted prefix and a remaining tail, without enumerating
  arbitrary server chunk layouts, editor strings, plugin code or OS faults.
  The actor and object bounds above are fixed. The worker schedules exercise
  a smaller input language against the actual implementation.
* The proofs model the policy. They do not verify OCaml, SQLite, the
  server or completeness of dependency extraction. Coverage includes
  cardinality changes and same-identity recreation. Arbitrary schema
  conversions, partial merges, undo of another person's work and rollback
  of an already accepted server prefix are outside this scope.
* Undo stacks are session-local. Retained records support inspection,
  with no automatic restore or recovery UI. A full graph replacement
  resets the client store. Back up the store before replacing it.
