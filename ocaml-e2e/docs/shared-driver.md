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
the isolated graph fixture, and the existing editor scenarios.
It requires an interactive macOS desktop session on a disposable test
account. Native startup can restore credentials from the account's
Keychain, which is outside the fixture's filesystem roots.

On a configured macOS build machine, run
`python3 deps/ui/ocaml_host/build.py` from the repository root to build the
[ad hoc-signed app bundle](../../deps/ui/ocaml_host/README.md#packaging)
with its matching worker. Set `NATIVE_APP` to that bundle's absolute path
and run:

```sh
opam exec -- dune build --root ocaml-e2e @native/test_native
LOGSEQ_NATIVE_HOST_BIN="$NATIVE_APP/Contents/MacOS/LogseqNative" \
LOGSEQ_DB_WORKER_BIN="$NATIVE_APP/Contents/Resources/logseq-db-worker" \
LUI_GPU=metal node --test \
  --test-name-pattern='^shared-(insert-edit-and-readback|enter-creates-sibling-blocks|backspace-merges-at-block-start)$' \
  ocaml-e2e/_build/default/native/test_native/native/test_shared_editor_native.js
```

The first macOS run must verify startup, socket access, all three assertions,
and cleanup of the owned host and worker. The starter lane covers injected
SDL input and block readback. System clipboard cases still use an X11
fixture. Real input, IME, native menus, and accessibility need a separate
macOS smoke run on the signed bundle. Keep the semantic lane out of CI
until the starter passes on a macOS runner with a usable desktop session.

## Windows lane prerequisites

The Windows native host has no protocol v1 listener. Reuse the JSON request
and reply schema and SDL dispatch once a Windows local transport is in
place. A named pipe restricted to the fixture's Windows user would let the
Node client use the same stream framing. The host needs Windows-appropriate
checks for ownership and isolation of the fixture roots. The Windows
launcher also needs a way to stop its owned host and worker together, such
as a Job Object, in place of the POSIX process-group cleanup.

Build the experimental Windows native host and worker with
`deps/ui/ocaml_host/build.py`. Start with the same three editor scenarios
on an interactive Windows desktop. Clipboard setup and real input/UI
Automation smoke coverage require separate Windows work. The existing
Windows release job packages Electron with a native DB worker.

## Native RTC readiness

The native desktop initializes the RTC flows and the native worker
implements sync. The existing Web RTC tests use the local db-sync adapter
and a browser init script to set the server URL and test session.
Native startup restores credentials through the OS credential store.
The native fixture has no isolated account provisioning or two-client
sync fixture. A native RTC lane needs a supported way to give two
disposable profiles test credentials, point both at the local server,
and observe a change made in one host arriving in the other. Keep the
existing Web RTC suite as the end-to-end sync lane until that path is
validated on the native host.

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
