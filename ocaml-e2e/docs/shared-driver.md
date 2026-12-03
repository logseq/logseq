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
   adapts the existing Playwright infrastructure. The Linux adapter in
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
