# Shared web/native E2E driver architecture

This directory is the canonical home of Logseq's shared end-to-end scenarios.
The goal is write-once coverage for product behavior that is common to the web
app and the experimental native desktop host.

## Layers

1. **Shared scenarios** (`lib/shared_*.ml`) express product behavior only:
   open a page, edit blocks, move through the outliner, copy/paste, undo, and
   inspect the resulting block tree. They must not use CSS selectors, screen
   coordinates, browser APIs, SDL details, or platform-specific timing.
2. **Driver contract** (`lib/e2e_driver.ml`) is the narrow boundary consumed
   by those scenarios. It exposes semantic actions and semantic readbacks.
   New operations should be added only when a real shared scenario needs
   them.
3. **Platform adapters** implement the contract. `lib/e2e_driver_web.ml`
   adapts the existing Playwright infrastructure. The native adapter in
   `native/e2e_driver_native.ml` uses the SDL host's opt-in protocol v1.
4. **Lane tests** (`test/test_shared_*.ml`) bind scenarios to a concrete
   adapter. A scenario file should be runnable unchanged by web and native
   lanes.

## Run the Linux native editor lane

Build the [native SDL host and DB worker](../../deps/ui/ocaml_host/README.md)
first. The lane uses Node.js, Xvfb, xauth, and xclip. From the repository root:

```sh
opam exec -- dune build --root ocaml-e2e @native/test_native
xvfb-run -a -s '-screen 0 1440x1000x24' node --test \
  ocaml-e2e/_build/default/native/test_native/native/test_shared_editor_native.js
```

Set `LOGSEQ_NATIVE_HOST_BIN` or `LOGSEQ_DB_WORKER_BIN` to use binaries from
another build directory. The fixture starts a separate host and worker with
a fresh graph and UI state for each scenario. Run it on a private display
because the paste scenario owns the X11 clipboard via xclip and sends Ctrl+V
through the host's SDL input path.

The native lane binds the shared editor, navigation, metadata, query,
command, exchange, and asset cases in `native/test_shared_editor_native.ml`.
The adapter waits for host quiescence after input and polls semantic state
when it needs a worker result, such as a newly opened page, a saved block
title, a query result, or a reloaded asset.

## macOS starter lane

This opt-in lane reuses protocol v1 over the same private Unix socket,
the isolated graph fixture, and the existing editor scenarios. The host
keeps its SDL window hidden and renders offscreen so desktop input cannot
interrupt the socket-driven search and editing actions.
It requires an interactive macOS desktop session on a disposable test
account. Native startup can restore credentials from the account's
Keychain, which is outside the fixture's filesystem roots.

On a configured macOS build machine, first run
`pnpm install --frozen-lockfile` from the repository root in a fresh
worktree. The native bundle scripts import root dependencies such as
`postcss`; `NODE_PATH` does not make those ESM imports resolve. Then run
`python3 deps/ui/ocaml_host/build.py` from the repository root to build the
[ad hoc-signed app bundle](../../deps/ui/ocaml_host/README.md#packaging)
with its matching worker. Set `NATIVE_APP` to that bundle's absolute path
and run:

```sh
opam exec -- dune build --root ocaml-e2e @native/test_native
LOGSEQ_NATIVE_HOST_BIN="$NATIVE_APP/Contents/MacOS/LogseqNative" \
LOGSEQ_DB_WORKER_BIN="$NATIVE_APP/Contents/Resources/logseq-db-worker" \
LUI_GPU=metal node --test \
  --test-name-pattern='^(shared-(insert-edit-and-readback|enter-creates-sibling-blocks|backspace-merges-at-block-start|search-opens-created-page|saved-page-survives-restart|page-reference-appears-in-linked-references)|native-(code-block-opens-editor|search-result-keys))$' \
  ocaml-e2e/_build/default/native/test_native/native/test_shared_editor_native.js
```

The macOS lane covers injected SDL input, block readback, the code editor,
and opening a page through search both before and after a host restart.
System clipboard cases still use an X11 fixture. Real input, IME, native
menus, and accessibility need a separate macOS smoke run on the signed
bundle.

## Windows lane prerequisites

OCaml supports `Unix.PF_UNIX` on Windows 10 version 1803 and later,
starting with OCaml 4.14. The blocker for reusing the socket directly is
the current Node client. On Windows, Node 22 routes
`net.createConnection(path)` through libuv's named-pipe backend. That path
calls `CreateFileW` for pipe IPC and cannot connect to the host's Winsock
AF_UNIX socket. An AF_UNIX lane would need a Winsock-capable client or
bridge. The v1 JSON framing and SDL input dispatch can be reused.

A Windows listener must enforce ownership and ACLs for the fixture
directory, its `root`, `graphs` and `state` children, and the socket.
OCaml's Windows `getuid` returns a constant, so the current POSIX owner and
mode checks cannot establish Windows isolation. Verify that a different
unprivileged Windows account cannot connect. The launcher also needs to
contain and stop the owned host and worker on normal exit, restart, and
failure, for example with a Job Object.

The Windows lane is disabled. Build the experimental Windows native host
and worker with `deps/ui/ocaml_host/build.py`. Verify connectivity,
isolation, and cleanup before running the same three editor scenarios on
an interactive Windows desktop. Clipboard setup and real input/UI
Automation smoke coverage require separate Windows work. The existing
Windows release job packages Electron with a native DB worker.

## Native RTC lane

The Linux native RTC lane runs two isolated SDL hosts against the local
db-sync node adapter. Each host receives a disposable profile, the local
sync server URL, and test-only credentials through fixture environment
variables. The scenario uses the real all-graphs UI to create a non-E2EE
remote graph on the first host, downloads it on the second host, and then
verifies block edits in both directions through semantic block readbacks.
It uses the RTC journal position and pending counts exposed by protocol
v1 to wait for quiescence instead of fixed sleeps.

Build the native host, worker, db-sync node adapter, and test runner
first, then run from the repository root on a private X display:

```sh
opam exec -- dune build --root ocaml-e2e @native/test_native
xvfb-run -a -s '-screen 0 1440x1000x24' node ocaml-e2e/native/run-rtc-linux.cjs
```

The runner owns the temporary db-sync server and removes its data when it
exits. Set `LOGSEQ_NATIVE_E2E_KEEP=1` only when debugging to preserve the
server data and native fixture directories. Web RTC remains the broader
browser sync matrix; this lane is the native two-client smoke contract.
macOS can reuse the same fixture once its packaged host is validated with
the lane, but Windows still lacks a supported native transport.

## Run the Linux X11 input smoke

Build the [native SDL host and DB worker](../../deps/ui/ocaml_host/README.md)
and install Node.js, Xvfb, xauth, xdotool, and xwininfo (from `x11-utils`
on Debian and Ubuntu). Run from the repository root on a private X display:

```sh
xvfb-run -a -s '-screen 0 1600x1000x24' node --test ocaml-e2e/smoke/linux-x11.cjs
```

The smoke uses the same isolated host fixture and binary overrides as the
native editor lane. It uses xdotool to focus the fixture window, click
Search and the Create Page result, type two blocks, and press Escape. Click
positions come from retained-tree rectangles and the X11 client origin
reported by xwininfo. Use a screen large enough to fit the native window.
Protocol v1 supplies target discovery, quiescence,
and the final assertion that the editor closed and the page contains
exactly two sibling blocks. This command runs independently of the shared
editor scenarios.

## Run the Web RTC shard

The Ubuntu `refactor/lui` workflow runs `test_rtc_extra_part2.js#1/4`
(`issue-683-paste-large-block-test`). It creates a synced graph in
Chromium, pastes a large block, waits for the other Chromium client to
apply the transaction, and validates both graphs. The runner uses a fresh
local db-sync server and the test account on each invocation.

Build the Web app and DB worker as in the Ubuntu workflow and serve
`static/` on port 3002 with `node scripts/serve-static.mjs 3002`. Then
run the following from the repository root with Java 21 and the Clojure CLI:

```sh
pnpm exec playwright install --with-deps chromium
pnpm --dir deps/db-sync install --ignore-workspace --frozen-lockfile
pnpm --dir deps/db-sync build:node-adapter
opam exec -- dune build --root ocaml-e2e @test/test_node
cd ocaml-e2e
node parallel-runner.mjs --rtc-retries 0 --timeout 120 \
  --only-shard 'test_rtc_extra_part2.js#1/4'
```

The fixtures create graphs via All graphs and the LUI sync and encryption
checkboxes. They wait for the active graph's cloud indicator to report
`on idle`, and read transaction numbers from the hidden
`[data-testid="rtc-tx"]` element. These observations come from the same
LUI sync state. The idle timeout log includes the cloud classes, transaction
readout, browser connectivity and recent messages.

### Remaining Web RTC shards

The diagnostic run used four RTC workers, no retries, a 90-second fast
timeout, and a 105-second slow timeout:

```sh
DEBUG=pw:api node parallel-runner.mjs --include-slow --rtc-concurrency 4 \
  --rtc-retries 0 --timeout 90 --slow-timeout 105 test_rtc_
```

One of the 13 pinned tasks passed in that run (`test_rtc_extra_part2.js#1/4`).
The other rows below record the last observed failure or timeout. The basic
shard subsequently passed in isolation after moving validation before
remote graph deletion.

| Pinned task | Result | Last observed step |
| --- | --- | --- |
| `test_rtc_basic.js` | Pass in isolation | Previously waited for idle after deleting the remote graph. Both clients now validate before cleanup. |
| `test_rtc_extra.js#1/6` | 90s timeout | A LUI `.ed-line` span intercepts the click on the long-title editor textarea. |
| `test_rtc_extra.js#2/6` | Failed | Waits for the mounted block's `.property-k` text `rtc-live-property`. |
| `test_rtc_extra.js#3/6` | 90s timeout | A LUI `.ed-line` span intercepts the textarea click during the outliner conflict case. |
| `test_rtc_extra.js#4/6` | Failed | Waits for the `(Dev) RTC Stop` command palette result. |
| `test_rtc_extra.js#5/6` | 90s timeout | A LUI `.ed-line` span intercepts the textarea click in the property case. |
| `test_rtc_extra.js#6/6` | 90s timeout | A LUI `.ed-line` span intercepts the textarea click in the outliner case. |
| `test_rtc_extra.js#slow:rtc-task-blocks-test` | 105s timeout | Waits for `.ui__popover-content` in the task editor. |
| `test_rtc_extra_part2.js#2/4` | 90s timeout | A LUI `.ed-line` span intercepts the textarea click in the multiple-block paste case. |
| `test_rtc_extra_part2.js#3/4` | Failed | Waits for the `convert to tag` page menu item. |
| `test_rtc_extra_part2.js#4/4` | 90s timeout | Waits for `.ui__popover-content` in the asset case. |
| `test_rtc_extra_part2.js#slow:online-two-clients-u` | 105s timeout | LUI `.ed-line` spans intercept textarea clicks in both clients during the undo/redo stress case. |

## Rules

- Shared scenarios must assert product state (block tree, editing text,
  route/page identity, clipboard-visible structure), not implementation
  details.
- Web-only DOM assertions stay in existing web tests or in explicitly
  web-only lanes.
- Native input injection belongs at the host input-event boundary, not by
  calling high-level outliner operations directly.
- Asynchronous platforms must expose quiescence through the driver instead
  of pushing fixed sleeps into scenarios. Temporary sleeps in the first web
  slice mark places where the native contract needs an explicit settled
  signal.
- The xdotool/computer-use harness is a smoke lane for real input and OS
  integration. It must not become the main semantic native driver.

## Milestone mapping

- Phase 0: machine-generated clj-e2e coverage inventory (separately owned).
- Phase 1: this driver contract plus the first web editor/outliner/
  clipboard slice.
- Phase 2: native semantic test-control endpoint and native adapter.
- Phase 3: maintained real-input smoke lane.
- Phase 4: shared coverage for editor/outliner/clipboard, navigation,
  sidebar, references, properties, tags, queries/views, commands, assets,
  persistence, and EDN import/export.
- Phase 5: RTC and additional native platforms.
