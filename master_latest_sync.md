# Latest master sync

- Master commit `7b80180ba1d07281ee27d7b22e689eeb4d8440dc`
- Previous audited master commit `da0ec280f674699940bf781d36bf9c54ad6a4a47`
- LUI base `3320c4334a9f805d6c8f8f6d2fc8ae685a0ff4e0`
- Audit date 2026-12-17

The range contains 31 first-parent updates. Changes to shared code apply
directly. The active UI, worker and desktop implementations use OCaml and
Melange, so the corresponding behavior is ported at their existing entry points.

| Master change | LUI sync |
| --- | --- |
| `004026859c`, `80c3eab347`, `2955674897` | Keep typing after completion, carry stable page or block targets through search and save the editing buffer across navigation and focus changes. |
| `18401fb02c` | Includes `fb0b57397c` and `f22dc74ac8`. Share OAuth configuration, refresh expired tokens on start and reconnect, and reject late responses after stop or session replacement. |
| `20ab817b24` | Carry missing attachment metadata to sync details. Require confirmation and recheck the target before removal. |
| `3b050dfb7e` | Skip unavailable local attachments during import. Preserve unrelated links, visible descriptions and remote PDFs. |
| `8e70ad5d5f` | Copy local and self-hosted graph links with the Logseq protocol. Keep cloud graph links on the web. |
| `ed1a6accc1`, `ce0a7a0caa`, `93bc2776df` | Add keypad zoom accelerators and a window visibility timeout. Pass system CA support to desktop workers. |
| `188f9bc911`, `98c290685a` | Convert duplicate values to shared choices, copy open values per owner, validate replacements, release unused copies and preserve property values during sibling drops. |
| `37a9c23387` | Update journal titles and names on format changes and restore. Schema 65.40 repairs stale names, including graphs already on 65.39. |
| `f37af754cd`, `f0fe362360` | Sanitize exported graph names and restrict web backup pruning to timestamped database files. |
| `4c775aaa62`, `ad2da628b1` | Leave the editor unchanged when the video player is unavailable. Keep arrow navigation inside link fields. |
| `983dc31b2f` | Honor explicitly expanded journal queries and keep the collapsed default. |
| `2b2428f561` | Resolve semantic moves against the current tree and reject descendant targets in shared sync handling. |
| `73fdce9d67`, `57cc811ef6` | Import Indonesian translations for graph and import workflows. |
| `a0a79e3caf`, `610bd510bd` | Check local dates across supported time zones. Use observable editor and page state in the OCaml browser tests. |
| `c3a90e62bb` | Support nightly and ARM64 Linux installations and test installation and replacement paths. |
| `20821431aa` | Sync shared SQLite batch recovery and server address allocation. Serialize file KV writes across runtimes. Exercise the existing graph transaction and failure fence. |
| `2752f91581`, `a71860fd3a` | Expose tree insertion and block moves through desktop MCP and the SDK. Resolve positions at transaction time, preserve literal tags and avoid mutating referenced entities. |
| `1013dfca7a` | The existing gallery setter awaits the property ID and rechecks the route and graph before saving. |
| `e8670c9d1a`, `eda865059c`, `7b80180ba1` | Bound initial node hydration, expand from 20 to 100 without losing selection, rank multiword results and filter candidates by class hierarchy. |

## Verification

- Built the native UI library, browser UI and worker. The UI suite passed 8,070 checks.
- Ran native and Melange worker tests, including sync simulations, storage failure cases, journal migration, delayed authentication responses and large scoped searches.
- The shared sync server passed 296 tests and the CLI passed 450. Graph lifecycle and Linux installer tests passed. The installer tests used GNU coreutils on macOS.
- Seven browser cases passed for the calculator, link fields, reference completion, navigation and cross-block edits.
- A loopback MCP client exercised desktop server startup, tool discovery, tree insertion, moves, dry runs and reads against a disposable browser graph. Configuration and Electron IPC used test doubles. A packaged Electron build and IME composition were outside this run.

## Known limits

The current platform file API reads linked local PDFs to check readability
and obtain their size. Very large files can increase peak memory.

The changed-file UI text lint passed. Full translation validation stops at
the same Unicode literal in `deps/ui/src/export/export_formats.ml` on both
the base and the updated tree. The default outliner runner could not resolve
`d/schema`. An isolated Shadow CLJS run reproduced the same two bidirectional
property lookup-count failures on both trees. Four linked-asset cases passed
in a separate harness.
