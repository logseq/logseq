# Latest master sync

- Master commit `da0ec280f674699940bf781d36bf9c54ad6a4a47`
- Previous audited master commit `a9725a525f809d51b8a924625828fb6af7807307` from PR #14948
- LUI base `2bb8c4e7b185c885803cedafe2069257b69f92df`
- Audit date 2026-12-12

The audit compared the content and behavior of all 28 first-parent updates in
the master range against the active LUI, OCaml worker, CLI, and shared sync
server implementations. The shared libraries receive the applicable upstream
patches. The LUI and OCaml implementations retain their current entry points
and storage model.

| Master change | LUI sync |
| --- | --- |
| `1c9667b655` | Coalesce temporary snapshot storage opens, close stale imports, and persist the imported snapshot once. Retain native graph ownership checks and temporary SQLite databases. |
| `19f73ba835` | Sync the self-hosted PAT routes and honor the server's eligible graph list in settings. The token list can be retried. |
| `69f838d44a` | Reuse the resolved snapshot AES key. LUI already handles Enter in the password dialog and keeps desktop credentials in the host keychain. |
| `da89364070` | Bump desktop release metadata to 2.0.4. |
| `29435cb47b`, `f99ea0bbae` | Complete desktop graph navigation after the snapshot. Persist and resume attachment work with at most four simultaneous snapshot asset downloads. |
| `2707757922` | Explicitly preserve an untitled target when inserting CLI siblings. |
| `30a88c22de` | The OCaml rejected-overlay path rebuilds the projection with an empty server-order delta, which avoids regenerating automatic order repairs. |
| `bf461a4b5f`, `eca7aa2b25` | Apply the encrypted-reference deletion and deletion-effect checks to the shared sync server and outliner. |
| `62ee16975b` | Apply the shared outliner journal-option correction. |
| `9d5bc5bb5f` | Sync schema 65.39, backfill missing journal creation timestamps, and preserve migration classification in sync metadata. |
| `4b57ff485d` | Remove the failed-transaction warning from the sync indicator popup. |
| `b077750ad1` | Detect sockets stuck connecting and reschedule failed initial native handshakes. |
| `75faacd359` | Manager-only graph deletion was already present and covered in the shared server. |
| `4f854df485` | Keep internal exception details in logs and return generic server errors. |
| `8ed91f3f44` | The ordered-list insertion and replay behavior was already implemented in LUI by #15034. |
| `3c80116f3f`, `0c56b6f913` | Sync the Japanese PAT labels and Indonesian account translations. |
| `1614bddaa3` | Apply shared tag-view changes. The OCaml view engine already honors class-scoped defaults in filters and sorting. |
| `15d13c5abd` | Treat UUID references in code and math titles as literal text. |
| `d277bcfe07` | The LUI code editor already associates blur and save with the edited block's UUID. |
| `964bba8e08` | Port SDK batch UUID validation, reference preservation, and move-before ordering. |
| `7a5e929252` | Sync Journal Bots, the bot CLI command, and its pinned reducer dependency. Bridge the Journal revision query to the OCaml worker's live revision. |
| `fc2c56a8c2` | Run the renderer transaction pipeline for remote migration batches while deferring migration validation. |
| `f707e070a9` | Use compact gutters for simple numbered siblings and reserve a stable wider gutter for virtual rows and groups with wide markers or icons. |
| `d9446a165c` | Copy synced page and block links with the app.logseq.com hash route. |
| `da0ec280f6` | The shared LUI publish request already escapes non-ASCII metadata headers on Web and Native. |

The native snapshot asset test reproduced the invocation waiting on a held
attachment before the port. The updated path returns immediately, coalesces
repeated requests, retains pending work on failure, and clears the persisted
marker after a successful retry. A packaged native worker also opened an
imported graph in about 1.4 ms while a local server was still withholding
the attachment body. The file appeared after the server released the body.

The shared server passed 259 tests. The native sync suite passed 290 tests,
and the UI suite passed 7,397 checks. The CLI passed 449 tests and the
untitled-sibling and Journal Bot end-to-end cases. The Journal Bot case used a
local graph and a deterministic agent stub.

The original LUI base reproduces two PDF asset-link failures in the native
import suite. Full translation validation also stops at an existing Unicode
literal in the plugin logs view.
