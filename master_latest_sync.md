# Latest master sync

- Master commit `e7967480bbf88cdfa227030739e30b50f2e293a0`
- Previous audited master commit `7b80180ba1d07281ee27d7b22e689eeb4d8440dc`
- LUI base `a6039d1829d7c3dd9a13d1dfaef9528cb0d6694e`
- Audit date 2026-12-19

The range contains 26 first-parent updates. Shared changes apply directly.
The UI and database worker use the corresponding OCaml and Melange entry points.

| Master change | LUI sync |
| --- | --- |
| `3bd1bfd04d`, `6cf551b835` | Match slash commands on input. Dismiss a bare slash before trailing whitespace and break score ties by command name. Test Enter before keyup and the first match for /time. |
| `e68448fa40` | Render inline and display math inside reference labels. Keep the target and brackets together and preserve standalone math layout. |
| `df638e1722` | Offer encryption on local graph upload, default it on and carry an explicit choice through graph creation. Share the confirmation with the collaborators view. |
| `0bd1af724b`, `f1538b9d4f`, `4ab7821cee`, `23ad31ee34`, `113be53119` | Revoke access before resetting storage. Queue permanent asset cleanup in migration 0011, handle encoded aliases and bound each background run. |
| `804c6644d7`, `eedeefaf88` | Open the property menu on secondary click and prevent the page menu from opening behind it. |
| `49926e1e62` | The LUI sidebar already refreshes on import. Test all five OG favorites immediately and after reload. |
| `df4fa89ba7` | Port shared graph routing and teardown. Abort admission and snapshot validation on close. Keep the LUI worker's existing checksum, receipt and pending-edit handling. |
| `dd71380f60`, `1388d31ebc` | Schedule named CLI bot tasks, link Journal results and follow-ups to tasks, shorten the links and remove the retired cloud bot backend. |
| `f1aff6024e` | Import 43 Spanish translations. The other 25 keys have no English owner on this branch. |
| `d6c74608a8`, `2578c835a7` | Reject duplicate root names before detaching pages. Recheck blank Library entries against live data before discarding them. |
| `3c714598c8`, `fef7cc87c6` | The HTML entry point already sets published_config and the SDK reads it before looking up the configuration file. The handler alias belongs to the ClojureScript tests. |
| `a663991752`, `a06d39d8ff`, `c96d9077e5`, `e7967480bb` | Require comparison videos on UX pull requests and apply the author and actor approval rules to active workflows. The branch already has cloud environment configuration and pins the OCaml toolchain. |
| `aba17e367e`, `c407c03987` | Both fixes target Electron, removed in `7a4dc6e86d`. The native app has no corresponding asset reveal handler or embedding sidecar. |

## Verification

- CLI on OCaml 5.5.2 passed 464 tests and the release configuration checks. Exercised scheduling, listing, updating, repeating and cancelling tasks in a disposable graph.
- Shared outliner passed 197 tests. DB sync passed 301 tests and the Worker entry and discussion suites passed 31. Local SQLite migration and mock object storage checks covered 1,002 assets in two runs and isolation between graphs.
- LUI on OCaml 5.5.1 passed 8,173 UI checks and nine focused browser tests. Verified the final math layout again after adjusting the scoped reference style.
- Native search and sync suites passed. The native database suite passed 1,059 of 1,061 tests. The same listener payload and structured markup export failures reproduced on the LUI base.
- Translation validation, changed-file hardcoded text lint, workflow lint without ShellCheck and Git whitespace checks passed. No production deployment or live cloud upload was performed.
